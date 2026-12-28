# Caravanas do Templo

Agenda de ocupação do templo por dia e turno (manhã/tarde), alimentada pelos líderes de caravana.
Página estática (GitHub Pages) + Supabase (login, banco e regras).

## Como publicar

1. **Supabase → SQL Editor:** cole e execute todo o arquivo [`supabase/schema.sql`](supabase/schema.sql).
2. **Supabase → Authentication → Users → Add user → Create new user:**
   e-mail `admin@caravanas.app`, uma senha forte e marque **Auto Confirm User**.
   Depois execute o `schema.sql` de novo (ele dá o papel de administrador a esse usuário).
3. **Supabase → Authentication → Providers → Email:** desligue **Confirm email**.
4. **Supabase → Project Settings → API:** copie a *Project URL* e a chave *anon public* para [`docs/config.js`](docs/config.js).
5. **GitHub → Settings → Pages:** *Deploy from a branch*, branch `main`, pasta `/docs`.

O login do administrador é o usuário `admin` e a senha do passo 2. Os líderes são criados na aba **Líderes**.

## Como funciona
1. O líder da unidade (estaca ou ala) **solicita** a ida para um dia (terça a sábado) e turno, informando quantos têm e quantos não têm investidura.
2. O administrador (templo) vê a solicitação na aba **Solicitações** (com aviso de pendentes) e **aprova ou recusa**, com uma mensagem opcional.
3. O líder vê a resposta em **Minhas solicitações** ("podem ir" ou "não podem ir"), com aviso de novidade.
4. Só as solicitações **aprovadas** contam no calendário e nas vagas.

## Regras (aplicadas no banco, não só na tela)
- Líderes só solicitam de **terça a sábado** (domingo e segunda: fechado). Também fica fechado nos períodos de manutenção da tabela `fechamentos` (hoje 03 a 17/04/2027 e 02 a 16/10/2027) e só enxergam/editam as suas. Editar uma solicitação aprovada a devolve para análise. O administrador também pode **registrar caravanas já aprovadas** para um líder, com repetição (semanal, a cada 15 dias/quinzenal = 14 dias, ou mensal = mesmo dia da semana e posição no mês); datas fechadas ou sem vaga são puladas e informadas, e dá para excluir uma série a partir de uma data ou só um mês dela. O líder **não cancela** (para manter o histórico); só o administrador exclui. O transporte é escolhido entre Van e Ônibus.
- Cada turno aceita no máximo **120 pessoas com investidura** (configurável), contando só as aprovadas; verde até 79, amarelo de 80 até o limite, vermelho quando lota. Quem vai sem investidura não entra na conta. Aprovar exige vagas livres.
- Todos os usuários logados veem a ocupação por dia, sem dados pessoais.

`legado-fastapi/` guarda a primeira versão, com servidor Python + SQLite (não é usada pelo GitHub Pages).
