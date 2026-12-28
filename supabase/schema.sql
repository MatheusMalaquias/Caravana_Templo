-- Caravanas do Templo — esquema do Supabase
-- Cole TUDO no SQL Editor do Supabase e execute. Pode ser executado de novo sem problema.

create extension if not exists pgcrypto with schema extensions;

-- ---------- tabelas ----------
create table if not exists public.perfis (
  id      uuid primary key references auth.users(id) on delete cascade,
  role    text not null check (role in ('admin','lider')),
  nome    text not null,
  usuario text not null unique,
  origem  text not null default '',
  tipo    text not null default 'estaca' check (tipo in ('estaca','ala'))
);

create table if not exists public.config (
  chave text primary key,
  valor text not null
);
insert into public.config(chave, valor) values ('capacidade_turno', '120') on conflict do nothing;
-- O limite agora conta só quem tem investidura (antes era o total de pessoas, 224).
update public.config set valor = '120' where chave = 'capacidade_turno' and valor = '224';

create table if not exists public.caravanas (
  id              bigint generated always as identity primary key,
  lider_id        uuid not null references public.perfis(id) on delete cascade,
  data            date not null,
  turno           text not null check (turno in ('manha','tarde')),
  com_investidura int  not null default 0 check (com_investidura between 0 and 1000),
  sem_investidura int  not null default 0 check (sem_investidura between 0 and 1000),
  pessoas         int  generated always as (com_investidura + sem_investidura) stored,
  transporte      text,
  obs             text,
  unidade         text not null,
  tipo_unidade    text not null check (tipo_unidade in ('estaca','ala')),
  created_at      timestamptz not null default now(),
  check (extract(isodow from data) between 2 and 6)
);
do $$
declare r record;
begin
  for r in select conname from pg_constraint
           where conrelid = 'public.caravanas'::regclass and contype = 'c' and pg_get_constraintdef(oid) ilike '%isodow%' loop
    execute format('alter table public.caravanas drop constraint %I', r.conname);
  end loop;
  alter table public.caravanas add constraint caravanas_dia_check check (extract(isodow from data) between 2 and 6);
end $$;
create index if not exists caravanas_data_turno on public.caravanas(data, turno);

-- Fluxo de solicitação: o líder pede, o administrador (templo) aprova ou recusa.
-- Linhas que já existiam ficam "aprovada"; as novas nascem "pendente".
alter table public.caravanas add column if not exists status text not null default 'aprovada';
alter table public.caravanas add column if not exists resposta text;
alter table public.caravanas add column if not exists decidido_em timestamptz;
alter table public.caravanas add column if not exists visto_lider boolean not null default true;
-- Caravanas criadas pelo administrador com repetição compartilham a mesma série.
alter table public.caravanas add column if not exists serie uuid;
alter table public.caravanas alter column status set default 'pendente';
do $$ begin
  if not exists (select 1 from pg_constraint where conname = 'caravanas_status_check') then
    alter table public.caravanas add constraint caravanas_status_check check (status in ('pendente','aprovada','recusada'));
  end if;
end $$;

-- ---------- segurança (RLS) ----------
create or replace function public.meu_papel() returns text
language sql stable security definer set search_path = public as
$$ select role from public.perfis where id = auth.uid() $$;

alter table public.perfis    enable row level security;
alter table public.config    enable row level security;
alter table public.caravanas enable row level security;

drop policy if exists perfis_ver on public.perfis;
create policy perfis_ver on public.perfis for select to authenticated
  using (id = auth.uid() or public.meu_papel() = 'admin');

drop policy if exists config_ver on public.config;
create policy config_ver on public.config for select to authenticated
  using (public.meu_papel() is not null);

drop policy if exists caravanas_ver on public.caravanas;
create policy caravanas_ver on public.caravanas for select to authenticated
  using (lider_id = auth.uid() or public.meu_papel() = 'admin');

-- Nenhuma política de escrita: todas as alterações passam pelas funções abaixo.
revoke all on public.perfis, public.config, public.caravanas from anon, authenticated;
grant select on public.perfis, public.config, public.caravanas to authenticated;

-- ---------- funções ----------
create or replace function public.exigir_admin() returns void
language plpgsql stable security definer set search_path = public as $$
begin
  if public.meu_papel() is distinct from 'admin' then
    raise exception 'Acesso de administrador negado';
  end if;
end $$;

-- Caravanas do mês, visíveis a qualquer usuário logado (sem dados pessoais).
create or replace function public.calendario_mes(p_mes text)
returns table(data date, turno text, unidade text, tipo text, pessoas int, com int, sem int, transporte text)
language plpgsql stable security definer set search_path = public as $$
declare ini date;
begin
  if public.meu_papel() is null then raise exception 'Sessão inválida ou expirada'; end if;
  if p_mes !~ '^\d{4}-\d{2}$' then raise exception 'Use o formato YYYY-MM'; end if;
  ini := (p_mes || '-01')::date;
  return query
    select c.data, c.turno, c.unidade, c.tipo_unidade, c.pessoas, c.com_investidura, c.sem_investidura, c.transporte
    from public.caravanas c
    where c.status = 'aprovada' and c.data >= ini and c.data < (ini + interval '1 month')::date
    order by c.data, c.turno;
end $$;

-- Cria (como solicitação pendente) ou edita (volta para análise) uma caravana do líder logado.
-- Garante terça a sábado e que as pessoas COM investidura caibam no limite do turno (aprovadas).
create or replace function public.salvar_caravana(
  p_id bigint, p_data date, p_turno text, p_com int, p_sem int,
  p_transporte text, p_tipo text, p_unidade text
) returns bigint
language plpgsql security definer set search_path = public as $$
declare v public.perfis; cap int; usado int; novo bigint; com int := coalesce(p_com,0); sem int := coalesce(p_sem,0);
begin
  select * into v from public.perfis where id = auth.uid();
  if v.id is null or v.role <> 'lider' then raise exception 'Apenas líderes de caravana podem cadastrar'; end if;
  if p_data is null or extract(isodow from p_data) not between 2 and 6 then raise exception 'Solicitações só podem ser feitas de terça a sábado (domingo e segunda o templo está fechado)'; end if;
  if p_turno not in ('manha','tarde') then raise exception 'Turno inválido'; end if;
  if p_transporte is null or p_transporte not in ('Van','Ônibus') then raise exception 'Escolha o transporte: Van ou Ônibus'; end if;
  if com < 0 or sem < 0 or com > 1000 or sem > 1000 then raise exception 'Quantidade inválida'; end if;
  if com + sem < 1 then raise exception 'Informe ao menos uma pessoa'; end if;
  if coalesce(p_tipo, v.tipo) not in ('estaca','ala') then raise exception 'Tipo de unidade inválido'; end if;

  perform pg_advisory_xact_lock(hashtext(p_data::text || p_turno));

  if p_id is not null then
    perform 1 from public.caravanas where id = p_id and lider_id = v.id;
    if not found then raise exception 'Caravana não encontrada'; end if;
  end if;

  select valor::int into cap from public.config where chave = 'capacidade_turno';
  select coalesce(sum(com_investidura), 0) into usado from public.caravanas
   where data = p_data and turno = p_turno and status = 'aprovada' and id is distinct from p_id;
  if usado + com > cap then
    raise exception 'Este turno só tem % vaga(s) de investidura disponível(is) (limite %). Reduza o número de pessoas com investidura ou escolha outro turno/dia.',
      greatest(0, cap - usado), cap;
  end if;

  if p_id is null then
    insert into public.caravanas(lider_id, data, turno, com_investidura, sem_investidura, transporte, unidade, tipo_unidade, status)
    values (v.id, p_data, p_turno, com, sem, nullif(p_transporte,''),
            coalesce(nullif(trim(p_unidade),''), v.origem), coalesce(p_tipo, v.tipo), 'pendente')
    returning id into novo;
    return novo;
  end if;
  update public.caravanas set data = p_data, turno = p_turno, com_investidura = com, sem_investidura = sem,
         transporte = nullif(p_transporte,''), unidade = coalesce(nullif(trim(p_unidade),''), v.origem),
         tipo_unidade = coalesce(p_tipo, v.tipo),
         status = 'pendente', resposta = null, decidido_em = null, visto_lider = true
   where id = p_id;
  return p_id;
end $$;

-- Só o administrador cancela/apaga uma caravana (o líder só solicita, para manter o histórico).
create or replace function public.apagar_caravana(p_id bigint) returns void
language plpgsql security definer set search_path = public as $$
begin
  delete from public.caravanas
   where id = p_id and public.meu_papel() = 'admin';
  if not found then raise exception 'Caravana não encontrada'; end if;
end $$;

-- O administrador registra uma caravana (já aprovada) para um líder, com repetição opcional:
-- semanal, quinzenal (de 14 em 14 dias, mesmo dia da semana) ou mensal (mesmo dia da semana e
-- mesma posição no mês, ex.: 2º sábado). Datas fechadas, inexistentes ou sem vaga de investidura
-- são puladas e informadas; as demais são criadas.
create or replace function public.registrar_caravanas_admin(
  p_lider uuid, p_tipo text, p_unidade text, p_data date, p_turno text,
  p_com int, p_sem int, p_transporte text, p_repete text, p_vezes int
) returns table(dia date, ok boolean, motivo text)
language plpgsql security definer set search_path = public as $$
declare
  cap int; usado int; n int; i int; d date; serie_id uuid := gen_random_uuid();
  com int := coalesce(p_com,0); sem int := coalesce(p_sem,0);
  ordem int; d1 date;
begin
  perform public.exigir_admin();
  if not exists (select 1 from public.perfis where id = p_lider and role = 'lider') then raise exception 'Escolha o líder responsável'; end if;
  if p_tipo not in ('estaca','ala') then raise exception 'Tipo de unidade inválido'; end if;
  if coalesce(trim(p_unidade),'') = '' then raise exception 'Informe o nome da unidade'; end if;
  if p_data is null or extract(isodow from p_data) not between 2 and 6 then raise exception 'A primeira data precisa ser de terça a sábado'; end if;
  if p_turno not in ('manha','tarde') then raise exception 'Turno inválido'; end if;
  if p_transporte is null or p_transporte not in ('Van','Ônibus') then raise exception 'Escolha o transporte: Van ou Ônibus'; end if;
  if com < 0 or sem < 0 or com > 1000 or sem > 1000 or com + sem < 1 then raise exception 'Quantidade inválida'; end if;
  if coalesce(p_repete,'nenhuma') not in ('nenhuma','semanal','quinzenal','mensal') then raise exception 'Repetição inválida'; end if;
  n := case when coalesce(p_repete,'nenhuma') = 'nenhuma' then 1 else coalesce(p_vezes, 0) end;
  if n < 1 or n > 52 then raise exception 'Informe de 2 a 52 ocorrências'; end if;
  if coalesce(p_repete,'nenhuma') <> 'nenhuma' and n < 2 then raise exception 'Informe de 2 a 52 ocorrências'; end if;

  select valor::int into cap from public.config where chave = 'capacidade_turno';
  ordem := (extract(day from p_data)::int - 1) / 7 + 1;

  for i in 0 .. n - 1 loop
    if p_repete = 'semanal' then d := p_data + 7 * i;
    elsif p_repete = 'quinzenal' then d := p_data + 14 * i;
    elsif p_repete = 'mensal' then
      d1 := (date_trunc('month', p_data) + make_interval(months => i))::date;
      d := d1 + ((extract(isodow from p_data)::int - extract(isodow from d1)::int + 7) % 7) + 7 * (ordem - 1);
      if date_trunc('month', d) <> date_trunc('month', d1) then
        dia := d1; ok := false; motivo := 'Em ' || to_char(d1, 'MM/YYYY') || ' não existe essa ocorrência do dia da semana (ex.: 5º sábado)'; return next; continue;
      end if;
    else d := p_data;
    end if;
    dia := d;
    if public.em_manutencao(d) then
      ok := false; motivo := 'Templo fechado para manutenção'; return next; continue;
    end if;
    if extract(isodow from d) not between 2 and 6 then
      ok := false; motivo := 'Dia fechado'; return next; continue;
    end if;
    perform pg_advisory_xact_lock(hashtext(d::text || p_turno));
    select coalesce(sum(c.com_investidura), 0) into usado from public.caravanas c
     where c.data = d and c.turno = p_turno and c.status = 'aprovada';
    if usado + com > cap then
      ok := false; motivo := 'Sem vagas de investidura (restam ' || greatest(0, cap - usado) || ')'; return next; continue;
    end if;
    insert into public.caravanas(lider_id, data, turno, com_investidura, sem_investidura, transporte, unidade, tipo_unidade,
                                 status, resposta, decidido_em, visto_lider, serie)
    values (p_lider, d, p_turno, com, sem, p_transporte, trim(p_unidade), p_tipo,
            'aprovada', 'Registrada pelo templo', now(), false,
            case when n > 1 then serie_id end);
    ok := true; motivo := null; return next;
  end loop;
end $$;

-- O administrador exclui esta caravana e todas as seguintes da mesma série (repetição).
create or replace function public.apagar_serie(p_id bigint) returns int
language plpgsql security definer set search_path = public as $$
declare c public.caravanas; n int;
begin
  perform public.exigir_admin();
  select * into c from public.caravanas where id = p_id;
  if not found then raise exception 'Caravana não encontrada'; end if;
  if c.serie is null then raise exception 'Esta caravana não faz parte de uma repetição'; end if;
  delete from public.caravanas where serie = c.serie and data >= c.data;
  get diagnostics n = row_count;
  return n;
end $$;

-- O administrador exclui só as caravanas do MÊS desta, dentro da mesma série; meses anteriores e seguintes ficam.
create or replace function public.apagar_serie_mes(p_id bigint) returns int
language plpgsql security definer set search_path = public as $$
declare c public.caravanas; n int;
begin
  perform public.exigir_admin();
  select * into c from public.caravanas where id = p_id;
  if not found then raise exception 'Caravana não encontrada'; end if;
  if c.serie is null then raise exception 'Esta caravana não faz parte de uma repetição'; end if;
  delete from public.caravanas
   where serie = c.serie and date_trunc('month', data) = date_trunc('month', c.data);
  get diagnostics n = row_count;
  return n;
end $$;

-- O administrador exclui TODA a repetição (todos os meses, passados e futuros).
create or replace function public.apagar_serie_toda(p_id bigint) returns int
language plpgsql security definer set search_path = public as $$
declare c public.caravanas; n int;
begin
  perform public.exigir_admin();
  select * into c from public.caravanas where id = p_id;
  if not found then raise exception 'Caravana não encontrada'; end if;
  if c.serie is null then raise exception 'Esta caravana não faz parte de uma repetição'; end if;
  delete from public.caravanas where serie = c.serie;
  get diagnostics n = row_count;
  return n;
end $$;

-- O administrador altera qualquer caravana (líder, unidade, data, turno, pessoas, transporte).
-- p_escopo: 'esta' | 'seguintes' | 'todas' (da mesma repetição). A data só muda na caravana editada;
-- os demais campos valem para todas do escopo. A situação (pendente/aprovada/recusada) é mantida;
-- caravanas aprovadas continuam respeitando o limite de investidura (tudo ou nada).
create or replace function public.editar_caravana_admin(
  p_id bigint, p_lider uuid, p_tipo text, p_unidade text, p_data date, p_turno text,
  p_com int, p_sem int, p_transporte text, p_escopo text
) returns int
language plpgsql security definer set search_path = public as $$
declare
  c public.caravanas; r public.caravanas; cap int; usado int; n int := 0; nova date;
  com int := coalesce(p_com,0); sem int := coalesce(p_sem,0);
begin
  perform public.exigir_admin();
  select * into c from public.caravanas where id = p_id;
  if not found then raise exception 'Caravana não encontrada'; end if;
  if not exists (select 1 from public.perfis where id = p_lider and role = 'lider') then raise exception 'Escolha o líder responsável'; end if;
  if p_tipo not in ('estaca','ala') then raise exception 'Tipo de unidade inválido'; end if;
  if coalesce(trim(p_unidade),'') = '' then raise exception 'Informe o nome da unidade'; end if;
  if p_data is null or extract(isodow from p_data) not between 2 and 6 then raise exception 'A data precisa ser de terça a sábado'; end if;
  if p_turno not in ('manha','tarde') then raise exception 'Turno inválido'; end if;
  if p_transporte is null or p_transporte not in ('Van','Ônibus') then raise exception 'Escolha o transporte: Van ou Ônibus'; end if;
  if com < 0 or sem < 0 or com > 1000 or sem > 1000 or com + sem < 1 then raise exception 'Quantidade inválida'; end if;
  if coalesce(p_escopo,'esta') not in ('esta','seguintes','todas') then raise exception 'Escopo inválido'; end if;
  if p_escopo <> 'esta' and c.serie is null then raise exception 'Esta caravana não faz parte de uma repetição'; end if;

  select valor::int into cap from public.config where chave = 'capacidade_turno';
  for r in
    select * from public.caravanas
     where id = p_id
        or (coalesce(p_escopo,'esta') = 'todas' and serie = c.serie)
        or (p_escopo = 'seguintes' and serie = c.serie and data >= c.data)
     order by data
  loop
    nova := case when r.id = p_id then p_data else r.data end;
    perform pg_advisory_xact_lock(hashtext(nova::text || p_turno));
    if r.status = 'aprovada' then
      select coalesce(sum(com_investidura), 0) into usado from public.caravanas
       where data = nova and turno = p_turno and status = 'aprovada' and id <> r.id;
      if usado + com > cap then
        raise exception 'Em % não há vagas de investidura suficientes (restam % de %). Nada foi alterado.',
          to_char(nova, 'DD/MM/YYYY'), greatest(0, cap - usado), cap;
      end if;
    end if;
    update public.caravanas
       set lider_id = p_lider, tipo_unidade = p_tipo, unidade = trim(p_unidade), data = nova, turno = p_turno,
           com_investidura = com, sem_investidura = sem, transporte = p_transporte,
           visto_lider = case when lider_id = p_lider then visto_lider else false end
     where id = r.id;
    n := n + 1;
  end loop;
  return n;
end $$;

-- ---------- templo fechado para manutenção ----------
-- Para abrir ou fechar períodos, edite as linhas desta tabela (Table Editor do Supabase).
create table if not exists public.fechamentos (
  inicio date not null,
  fim    date not null check (fim >= inicio),
  motivo text not null default 'Manutenção',
  primary key (inicio, fim)
);
insert into public.fechamentos(inicio, fim) values
  ('2027-04-03', '2027-04-17'),
  ('2027-10-02', '2027-10-16')
on conflict do nothing;
alter table public.fechamentos enable row level security;
drop policy if exists fechamentos_ver on public.fechamentos;
create policy fechamentos_ver on public.fechamentos for select to authenticated using (true);
revoke all on public.fechamentos from anon, authenticated;
grant select on public.fechamentos to authenticated;

create or replace function public.em_manutencao(p_data date) returns boolean
language sql stable security definer set search_path = public as $$
  select exists (select 1 from public.fechamentos where p_data between inicio and fim)
$$;

-- Vale para qualquer caminho (pedido, registro, edição, aprovação). Recusar e excluir continuam permitidos.
create or replace function public.barrar_manutencao() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if new.status <> 'recusada' and public.em_manutencao(new.data) then
    raise exception 'O templo está fechado para manutenção em %. Escolha outra data.', to_char(new.data, 'DD/MM/YYYY');
  end if;
  return new;
end $$;
drop trigger if exists caravanas_manutencao on public.caravanas;
create trigger caravanas_manutencao before insert or update of data, status on public.caravanas
  for each row execute function public.barrar_manutencao();

-- O administrador aprova ou recusa uma solicitação. Aprovar exige vagas livres no turno.
create or replace function public.decidir_caravana(p_id bigint, p_aprovar boolean, p_resposta text) returns void
language plpgsql security definer set search_path = public as $$
declare c public.caravanas; cap int; usado int;
begin
  perform public.exigir_admin();
  select * into c from public.caravanas where id = p_id;
  if not found then raise exception 'Solicitação não encontrada'; end if;
  perform pg_advisory_xact_lock(hashtext(c.data::text || c.turno));
  if p_aprovar then
    select valor::int into cap from public.config where chave = 'capacidade_turno';
    select coalesce(sum(com_investidura), 0) into usado from public.caravanas
     where data = c.data and turno = c.turno and status = 'aprovada' and id <> p_id;
    if usado + c.com_investidura > cap then
      raise exception 'Não há vagas de investidura suficientes: restam % de % neste turno e a solicitação tem % com investidura.',
        greatest(0, cap - usado), cap, c.com_investidura;
    end if;
  end if;
  update public.caravanas
     set status = case when p_aprovar then 'aprovada' else 'recusada' end,
         resposta = nullif(trim(coalesce(p_resposta,'')), ''), decidido_em = now(), visto_lider = false
   where id = p_id;
end $$;

-- O líder marca as respostas do templo como lidas (some o aviso).
create or replace function public.marcar_vistas() returns void
language plpgsql security definer set search_path = public as $$
begin
  update public.caravanas set visto_lider = true
   where lider_id = auth.uid() and not visto_lider;
end $$;

create or replace function public.definir_capacidade(p_cap int) returns void
language plpgsql security definer set search_path = public as $$
begin
  perform public.exigir_admin();
  if p_cap is null or p_cap < 1 then raise exception 'Capacidade inválida'; end if;
  insert into public.config(chave, valor) values ('capacidade_turno', p_cap::text)
  on conflict (chave) do update set valor = excluded.valor;
end $$;

-- Passo 2 da criação de líder: o login (auth) é criado pelo app; aqui entra o perfil.
create or replace function public.criar_perfil(p_id uuid, p_nome text, p_usuario text, p_origem text, p_tipo text)
returns void
language plpgsql security definer set search_path = public as $$
begin
  perform public.exigir_admin();
  if p_tipo not in ('estaca','ala') then raise exception 'Tipo de unidade inválido'; end if;
  if coalesce(trim(p_nome),'') = '' or coalesce(trim(p_usuario),'') = '' or coalesce(trim(p_origem),'') = '' then
    raise exception 'Preencha nome, unidade e usuário';
  end if;
  update auth.users set email_confirmed_at = coalesce(email_confirmed_at, now()) where id = p_id;
  if not found then raise exception 'Login não encontrado'; end if;
  begin
    insert into public.perfis(id, role, nome, usuario, origem, tipo)
    values (p_id, 'lider', trim(p_nome), lower(trim(p_usuario)), trim(p_origem), p_tipo);
  exception when unique_violation then
    raise exception 'Usuário já existe';
  end;
end $$;

create or replace function public.descartar_login_sem_perfil(p_id uuid) returns void
language plpgsql security definer set search_path = public as $$
begin
  perform public.exigir_admin();
  delete from auth.users u where u.id = p_id and not exists (select 1 from public.perfis p where p.id = u.id);
end $$;

create or replace function public.redefinir_senha(p_id uuid, p_senha text) returns void
language plpgsql security definer set search_path = public, extensions as $$
begin
  perform public.exigir_admin();
  if length(coalesce(p_senha,'')) < 6 then raise exception 'A senha precisa ter ao menos 6 caracteres'; end if;
  update auth.users set encrypted_password = crypt(p_senha, gen_salt('bf')), updated_at = now()
   where id = p_id and exists (select 1 from public.perfis where id = p_id and role = 'lider');
  if not found then raise exception 'Líder não encontrado'; end if;
end $$;

create or replace function public.remover_lider(p_id uuid) returns void
language plpgsql security definer set search_path = public as $$
begin
  perform public.exigir_admin();
  if not exists (select 1 from public.perfis where id = p_id and role = 'lider') then
    raise exception 'Líder não encontrado';
  end if;
  delete from auth.users where id = p_id;   -- apaga também o perfil e as caravanas (cascade)
end $$;

do $$
declare f text;
begin
  foreach f in array array[
    'meu_papel()', 'exigir_admin()', 'calendario_mes(text)',
    'salvar_caravana(bigint,date,text,int,int,text,text,text)', 'apagar_caravana(bigint)', 'registrar_caravanas_admin(uuid,text,text,date,text,int,int,text,text,int)', 'apagar_serie(bigint)', 'apagar_serie_mes(bigint)', 'apagar_serie_toda(bigint)', 'editar_caravana_admin(bigint,uuid,text,text,date,text,int,int,text,text)',
    'definir_capacidade(int)', 'decidir_caravana(bigint,boolean,text)', 'marcar_vistas()', 'criar_perfil(uuid,text,text,text,text)',
    'descartar_login_sem_perfil(uuid)', 'redefinir_senha(uuid,text)', 'remover_lider(uuid)'
  ] loop
    execute format('revoke all on function public.%s from public, anon', f);
    execute format('grant execute on function public.%s to authenticated', f);
  end loop;
end $$;

-- ---------- administrador ----------
-- 1) No painel: Authentication > Users > Add user > "Create new user"
--    e-mail: admin@caravanas.app  | senha: (a sua)  | marque "Auto Confirm User".
-- 2) Rode este arquivo de novo (ou só o comando abaixo) para dar o papel de admin:
insert into public.perfis(id, role, nome, usuario, origem)
select id, 'admin', 'Administrador', 'admin', '' from auth.users where email = 'admin@caravanas.app'
on conflict (id) do nothing;
