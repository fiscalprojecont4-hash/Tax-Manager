-- =====================================================================
-- PROJECONT FISCAL — schema.sql
-- PostgreSQL 15+ / Supabase
--
-- Como aplicar: Supabase → SQL Editor → colar este arquivo inteiro → Run.
-- O arquivo é idempotente (pode rodar de novo sem duplicar nada).
--
-- Princípios (docs/fase-0/02-papeis-permissoes.md):
--   1. Isolamento por equipe desde a primeira tabela: toda linha de trabalho
--      carrega equipe_id e a RLS decide pelo servidor, nunca pelo navegador.
--   2. Quem não tem vínculo com nenhuma equipe não enxerga nada.
--   3. Filhos carregam equipe_id e uma FK composta com o pai — o banco recusa
--      uma linha filha apontando para o pai de outra equipe.
--   4. Toda mudança relevante cai em audit_log (ator, ação, antes, depois).
--   5. Nenhum dado de cliente neste arquivo. A carga de empresas é feita à
--      parte, direto no banco (o repositório é público).
--
-- Papéis por equipe (membros_equipe.papel):
--   gestor_fiscal  gerencia a equipe, aprova calendário e checklists
--   analista       opera tarefas, validações, empresas, projetos
--   revisor        revisa validações e achados
--   auditor        somente leitura (inclui audit_log)
-- Administrador do sistema = perfis.administrador (global, todas as equipes).
--
-- Seções:
--   0 Utilidades        5 Validações (checklist, achados)
--   1 Acesso            6 Projetos
--   2 Empresas          7 Calendário (eventos + obrigações oficiais)
--   3 Auditoria         8 Notificações
--   4 Tarefas           9 RLS · 10 Triggers · 11 Permissões
-- =====================================================================


-- ---------------------------------------------------------------------
-- 0. UTILIDADES
-- ---------------------------------------------------------------------

-- Funções auxiliares ficam em "private": o PostgREST (API do Supabase) só
-- expõe "public", então nada daqui vira endpoint.
create schema if not exists private;
revoke all on schema private from public;
grant usage on schema private to authenticated, service_role;

create or replace function private.cpf_valido(doc text)
returns boolean language plpgsql immutable as $$
declare
  s int; r int; i int;
begin
  if doc is null or doc !~ '^[0-9]{11}$' or doc ~ '^(.)\1{10}$' then return false; end if;
  s := 0;
  for i in 1..9 loop s := s + substr(doc, i, 1)::int * (11 - i); end loop;
  r := (s * 10) % 11; if r = 10 then r := 0; end if;
  if r <> substr(doc, 10, 1)::int then return false; end if;
  s := 0;
  for i in 1..10 loop s := s + substr(doc, i, 1)::int * (12 - i); end loop;
  r := (s * 10) % 11; if r = 10 then r := 0; end if;
  return r = substr(doc, 11, 1)::int;
end $$;

create or replace function private.cnpj_valido(doc text)
returns boolean language plpgsql immutable as $$
declare
  p1 int[] := array[5,4,3,2,9,8,7,6,5,4,3,2];
  p2 int[] := array[6,5,4,3,2,9,8,7,6,5,4,3,2];
  s int; r int; i int; d1 int;
begin
  if doc is null or doc !~ '^[0-9]{14}$' or doc ~ '^(.)\1{13}$' then return false; end if;
  s := 0;
  for i in 1..12 loop s := s + substr(doc, i, 1)::int * p1[i]; end loop;
  r := s % 11; d1 := case when r < 2 then 0 else 11 - r end;
  if d1 <> substr(doc, 13, 1)::int then return false; end if;
  s := 0;
  for i in 1..12 loop s := s + substr(doc, i, 1)::int * p2[i]; end loop;
  s := s + d1 * p2[13];
  r := s % 11;
  return (case when r < 2 then 0 else 11 - r end) = substr(doc, 14, 1)::int;
end $$;

create or replace function private.set_atualizado_em()
returns trigger language plpgsql as $$
begin
  new.atualizado_em := now();
  return new;
end $$;


-- ---------------------------------------------------------------------
-- 1. ACESSO: perfis, equipes, membros
-- ---------------------------------------------------------------------

-- Um perfil por usuário do Supabase Auth (criado automaticamente no cadastro).
create table if not exists public.perfis (
  id            uuid primary key references auth.users (id) on delete cascade,
  email         text not null,
  nome          text,
  administrador boolean not null default false,
  ativo         boolean not null default true,
  criado_em     timestamptz not null default now(),
  atualizado_em timestamptz not null default now()
);

create table if not exists public.equipes (
  id            uuid primary key default gen_random_uuid(),
  nome          text not null unique,
  descricao     text,
  ativa         boolean not null default true,
  criado_em     timestamptz not null default now(),
  atualizado_em timestamptz not null default now()
);

-- Um usuário pode ter mais de um papel na mesma equipe (uma linha por papel).
create table if not exists public.membros_equipe (
  equipe_id  uuid not null references public.equipes (id) on delete cascade,
  usuario_id uuid not null references public.perfis (id) on delete cascade,
  papel      text not null check (papel in ('gestor_fiscal','analista','revisor','auditor')),
  ativo      boolean not null default true,
  criado_em  timestamptz not null default now(),
  primary key (equipe_id, usuario_id, papel)
);
create index if not exists membros_equipe_usuario_idx on public.membros_equipe (usuario_id) where ativo;

-- Cria o perfil assim que o usuário se cadastra no Auth.
create or replace function private.criar_perfil()
returns trigger language plpgsql security definer set search_path = '' as $$
begin
  insert into public.perfis (id, email, nome)
  values (new.id, coalesce(new.email, ''), coalesce(new.raw_user_meta_data ->> 'nome', split_part(coalesce(new.email, ''), '@', 1)))
  on conflict (id) do nothing;
  return new;
end $$;

drop trigger if exists criar_perfil on auth.users;
create trigger criar_perfil after insert on auth.users
  for each row execute function private.criar_perfil();

-- Funções de permissão usadas por todas as policies. SECURITY DEFINER para
-- consultar membros_equipe sem recursão de RLS; search_path vazio por segurança.
create or replace function private.eh_admin()
returns boolean language sql stable security definer set search_path = '' as $$
  select coalesce(
    (select p.administrador from public.perfis p where p.id = auth.uid() and p.ativo), false)
$$;

create or replace function private.eh_membro(p_equipe uuid)
returns boolean language sql stable security definer set search_path = '' as $$
  select private.eh_admin() or exists (
    select 1 from public.membros_equipe m
    where m.equipe_id = p_equipe and m.usuario_id = auth.uid() and m.ativo)
$$;

create or replace function private.tem_papel(p_equipe uuid, p_papeis text[])
returns boolean language sql stable security definer set search_path = '' as $$
  select private.eh_admin() or exists (
    select 1 from public.membros_equipe m
    where m.equipe_id = p_equipe and m.usuario_id = auth.uid() and m.ativo
      and m.papel = any (p_papeis))
$$;

create or replace function private.tem_papel_em_alguma_equipe(p_papeis text[])
returns boolean language sql stable security definer set search_path = '' as $$
  select private.eh_admin() or exists (
    select 1 from public.membros_equipe m
    where m.usuario_id = auth.uid() and m.ativo and m.papel = any (p_papeis))
$$;

-- Os dois usuários participam de alguma equipe em comum? (para ver nomes de colegas)
create or replace function private.compartilham_equipe(p_usuario uuid)
returns boolean language sql stable security definer set search_path = '' as $$
  select exists (
    select 1 from public.membros_equipe a
    join public.membros_equipe b on b.equipe_id = a.equipe_id
    where a.usuario_id = auth.uid() and a.ativo and b.usuario_id = p_usuario and b.ativo)
$$;


-- ---------------------------------------------------------------------
-- 2. EMPRESAS (cadastro dos clientes)
-- ---------------------------------------------------------------------
-- Uma linha por CÓDIGO do Alterdata. O mesmo CNPJ pode aparecer em mais de um
-- código (ex.: várias inscrições da mesma empresa), por isso documento não é
-- único; cnpj_raiz agrupa matriz e filiais.
-- Contém CPF de pessoas físicas: dado pessoal (LGPD), protegido pela RLS.

create table if not exists public.empresas (
  id                 uuid primary key default gen_random_uuid(),
  codigo             integer unique,                       -- código no Alterdata
  tipo_pessoa        text not null check (tipo_pessoa in ('PJ','PF')),
  documento          text not null,                        -- só dígitos
  cnpj_raiz          text generated always as
                       (case when tipo_pessoa = 'PJ' then left(documento, 8) end) stored,
  razao_social       text not null,
  nome_fantasia      text,
  etiqueta           text,                                 -- ex.: 'Holding'
  -- perfil fiscal (docs/fase-0/03-perfil-fiscal-empresa.md)
  regime_tributario  text check (regime_tributario in
                       ('simples_nacional','lucro_presumido','lucro_real','mei','outro')),
  uf                 char(2),
  municipio          text,
  cnae_principal     text,
  beneficio_zfm      boolean not null default false,
  inscricao_suframa  text,
  procuracao_status  text check (procuracao_status in ('ativo','pendente','vencido','nao_se_aplica')),
  certificado_status text check (certificado_status in ('ativo','pendente','vencido','nao_se_aplica')),
  situacao_gestta    text check (situacao_gestta in ('ativo','sem_cadastro')),
  ativa              boolean not null default true,
  observacoes        text,
  criado_por         uuid references public.perfis (id) on delete set null default auth.uid(),
  criado_em          timestamptz not null default now(),
  atualizado_em      timestamptz not null default now(),
  constraint empresas_documento_valido check (
    (tipo_pessoa = 'PJ' and private.cnpj_valido(documento)) or
    (tipo_pessoa = 'PF' and private.cpf_valido(documento)))
);
create index if not exists empresas_documento_idx on public.empresas (documento);
create index if not exists empresas_raiz_idx      on public.empresas (cnpj_raiz);
create index if not exists empresas_razao_idx     on public.empresas (lower(razao_social));

-- Quais equipes atendem a empresa (N:N — uma empresa pode ser atendida por
-- mais de uma equipe). É este vínculo que libera a visibilidade.
create table if not exists public.empresa_equipes (
  empresa_id uuid not null references public.empresas (id) on delete cascade,
  equipe_id  uuid not null references public.equipes (id) on delete cascade,
  criado_em  timestamptz not null default now(),
  primary key (empresa_id, equipe_id)
);
create index if not exists empresa_equipes_equipe_idx on public.empresa_equipes (equipe_id);

create table if not exists public.inscricoes_estaduais (
  id         uuid primary key default gen_random_uuid(),
  empresa_id uuid not null references public.empresas (id) on delete cascade,
  uf         char(2) not null default 'AM',
  numero     text not null,
  ativa      boolean not null default true,
  criado_em  timestamptz not null default now(),
  unique (empresa_id, uf, numero)
);

create or replace function private.pode_ver_empresa(p_empresa uuid)
returns boolean language sql stable security definer set search_path = '' as $$
  select private.eh_admin() or exists (
    select 1 from public.empresa_equipes ee
    where ee.empresa_id = p_empresa and private.eh_membro(ee.equipe_id))
$$;

create or replace function private.pode_editar_empresa(p_empresa uuid)
returns boolean language sql stable security definer set search_path = '' as $$
  select private.eh_admin() or exists (
    select 1 from public.empresa_equipes ee
    where ee.empresa_id = p_empresa
      and private.tem_papel(ee.equipe_id, array['gestor_fiscal','analista']))
$$;

-- Empresa recém-criada, ainda sem vínculo: só quem criou enxerga/edita (para
-- conseguir vincular à equipe logo em seguida).
-- sem_vinculo() olha só empresa_equipes (não relê "empresas"), por isso funciona
-- no próprio INSERT ... RETURNING, onde a linha nova ainda não é visível a
-- consultas feitas dentro de funções.
create or replace function private.sem_vinculo(p_empresa uuid)
returns boolean language sql stable security definer set search_path = '' as $$
  select not exists (select 1 from public.empresa_equipes ee where ee.empresa_id = p_empresa)
$$;

create or replace function private.criada_por_mim_sem_vinculo(p_empresa uuid)
returns boolean language sql stable security definer set search_path = '' as $$
  select exists (select 1 from public.empresas e where e.id = p_empresa and e.criado_por = auth.uid())
         and private.sem_vinculo(p_empresa)
$$;

-- Tarefas, validações e projetos só podem apontar para empresas que a própria
-- equipe atende: a FK composta (empresa_id, equipe_id) usa a chave primária acima.


-- ---------------------------------------------------------------------
-- 3. AUDITORIA (log estruturado, somente inserção)
-- ---------------------------------------------------------------------

create table if not exists public.audit_log (
  id          bigint generated always as identity primary key,
  ocorrido_em timestamptz not null default now(),
  ator_id     uuid,                      -- null = job/serviço (service_role)
  equipe_id   uuid,                      -- null = registro global (ex.: empresas)
  acao        text not null check (acao in ('INSERT','UPDATE','DELETE')),
  entidade    text not null,             -- nome da tabela
  entidade_id text,
  antes       jsonb,
  depois      jsonb
);
create index if not exists audit_log_entidade_idx on public.audit_log (entidade, entidade_id, ocorrido_em desc);
create index if not exists audit_log_equipe_idx   on public.audit_log (equipe_id, ocorrido_em desc);

create or replace function private.registrar_auditoria()
returns trigger language plpgsql security definer set search_path = '' as $$
declare
  v_antes jsonb; v_depois jsonb; v_ref jsonb;
begin
  if tg_op in ('UPDATE','DELETE') then v_antes  := to_jsonb(old); end if;
  if tg_op in ('INSERT','UPDATE') then v_depois := to_jsonb(new); end if;
  if tg_op = 'UPDATE' and v_antes = v_depois then return null; end if;
  v_ref := coalesce(v_depois, v_antes);
  insert into public.audit_log (ator_id, equipe_id, acao, entidade, entidade_id, antes, depois)
  values (auth.uid(),
          nullif(v_ref ->> 'equipe_id', '')::uuid,
          tg_op, tg_table_name,
          coalesce(v_ref ->> 'id', v_ref ->> 'empresa_id'),
          v_antes, v_depois);
  return null;
end $$;


-- ---------------------------------------------------------------------
-- 4. TAREFAS
-- ---------------------------------------------------------------------

create table if not exists public.tarefas (
  id             uuid primary key default gen_random_uuid(),
  equipe_id      uuid not null references public.equipes (id) on delete cascade,
  empresa_id     uuid,                                   -- cliente, quando houver
  titulo         text not null,
  tipo           text not null default 'operacional'
                   check (tipo in ('operacional','estrategico','processual')),
  prioridade     text not null default 'normal'
                   check (prioridade in ('baixa','normal','alta','critica')),
  status         text not null default 'pendente'
                   check (status in ('pendente','andamento','impedimento','concluida','cancelada')),
  requerente     text not null default 'Interno',
  responsavel_id uuid references public.perfis (id) on delete set null,  -- null = sem delegado
  prazo          date,
  observacoes    text,
  notificar_email text,                                  -- "vincular à agenda de"
  concluida_em   timestamptz,
  criado_por     uuid references public.perfis (id) on delete set null default auth.uid(),
  criado_em      timestamptz not null default now(),
  atualizado_em  timestamptz not null default now(),
  unique (id, equipe_id),
  foreign key (empresa_id, equipe_id) references public.empresa_equipes (empresa_id, equipe_id)
);
create index if not exists tarefas_equipe_status_idx on public.tarefas (equipe_id, status, prazo);
create index if not exists tarefas_responsavel_idx   on public.tarefas (responsavel_id) where responsavel_id is not null;
create index if not exists tarefas_empresa_idx       on public.tarefas (empresa_id) where empresa_id is not null;

create or replace function private.definir_concluida_em()
returns trigger language plpgsql as $$
begin
  if new.status = 'concluida' and (tg_op = 'INSERT' or old.status is distinct from 'concluida') then
    new.concluida_em := now();
  elsif new.status <> 'concluida' then
    new.concluida_em := null;
  end if;
  return new;
end $$;


-- ---------------------------------------------------------------------
-- 5. VALIDAÇÕES: checklist versionado, validação por empresa/competência, achados
-- ---------------------------------------------------------------------

-- Modelo de checklist. Depois de publicado, os itens ficam imutáveis: mudar o
-- checklist = nova versão, e validações antigas continuam apontando para a sua.
create table if not exists public.checklist_modelos (
  id            uuid primary key default gen_random_uuid(),
  equipe_id     uuid not null references public.equipes (id) on delete cascade,
  nome          text not null,
  versao        integer not null default 1,
  publicado     boolean not null default false,
  ativo         boolean not null default true,
  criado_por    uuid references public.perfis (id) on delete set null default auth.uid(),
  criado_em     timestamptz not null default now(),
  atualizado_em timestamptz not null default now(),
  unique (equipe_id, nome, versao),
  unique (id, equipe_id)
);

create table if not exists public.checklist_itens (
  id        uuid primary key default gen_random_uuid(),
  modelo_id uuid not null,
  equipe_id uuid not null,
  ordem     integer not null,
  descricao text not null,
  unique (id, equipe_id),
  unique (modelo_id, ordem),
  foreign key (modelo_id, equipe_id) references public.checklist_modelos (id, equipe_id) on delete cascade
);

create table if not exists public.validacoes (
  id            uuid primary key default gen_random_uuid(),
  equipe_id     uuid not null references public.equipes (id) on delete cascade,
  empresa_id    uuid not null,
  competencia   date not null check (extract(day from competencia) = 1),   -- 1º dia do mês
  modelo_id     uuid not null,
  status        text not null default 'pendente'
                  check (status in ('pendente','andamento','impedimento','concluida','cancelada')),
  atividade     text not null default 'Geral',          -- ex.: EFD ICMS/IPI, EFD Contribuições, DCTF
  analista_id   uuid references public.perfis (id) on delete set null,   -- "Analista responsável"
  revisor_id    uuid references public.perfis (id) on delete set null,
  observacoes   text,
  concluida_em  timestamptz,                             -- preenchido quando status = 'concluida'
  criado_por    uuid references public.perfis (id) on delete set null default auth.uid(),
  criado_em     timestamptz not null default now(),
  atualizado_em timestamptz not null default now(),
  unique (id, equipe_id),
  foreign key (empresa_id, equipe_id) references public.empresa_equipes (empresa_id, equipe_id),
  foreign key (modelo_id, equipe_id)  references public.checklist_modelos (id, equipe_id)
);
create index if not exists validacoes_equipe_status_idx on public.validacoes (equipe_id, status, competencia desc);

create table if not exists public.validacao_itens (
  validacao_id  uuid not null,
  item_id       uuid not null,
  equipe_id     uuid not null,
  concluido     boolean not null default false,
  concluido_por uuid references public.perfis (id) on delete set null,
  concluido_em  timestamptz,
  primary key (validacao_id, item_id),
  foreign key (validacao_id, equipe_id) references public.validacoes (id, equipe_id) on delete cascade,
  foreign key (item_id, equipe_id)      references public.checklist_itens (id, equipe_id)
);

-- Achados de uma validação (mesmos campos de uma tarefa + categoria, que
-- alimenta o indicador "achados repetidos por categoria").
create table if not exists public.achados (
  id              uuid primary key default gen_random_uuid(),
  validacao_id    uuid not null,
  equipe_id       uuid not null,
  titulo          text not null,
  categoria       text,
  identificado    text,                                  -- "O que foi identificado"
  motivo          text,                                  -- "Por que isso não pode ocorrer"
  orientacao      text,                                  -- "Orientação / solução recomendada"
  tipo            text not null default 'operacional'
                    check (tipo in ('operacional','estrategico','processual')),
  prioridade      text not null default 'normal'
                    check (prioridade in ('baixa','normal','alta','critica')),
  status          text not null default 'pendente'
                    check (status in ('pendente','andamento','impedimento','concluida','cancelada')),
  requerente      text,
  prazo           date,
  responsavel_id  uuid references public.perfis (id) on delete set null,
  observacoes     text,
  notificar_email text,
  tarefa_id       uuid,                                  -- tarefa gerada a partir do achado
  criado_por      uuid references public.perfis (id) on delete set null default auth.uid(),
  criado_em       timestamptz not null default now(),
  atualizado_em   timestamptz not null default now(),
  foreign key (validacao_id, equipe_id) references public.validacoes (id, equipe_id) on delete cascade,
  foreign key (tarefa_id, equipe_id)    references public.tarefas (id, equipe_id) on delete set null (tarefa_id)
);
-- Caminho de atualização (bancos criados com versões anteriores deste arquivo)
alter table public.validacoes add column if not exists atividade   text not null default 'Geral';
alter table public.validacoes add column if not exists analista_id uuid references public.perfis (id) on delete set null;
alter table public.achados    add column if not exists identificado text;
alter table public.achados    add column if not exists motivo       text;
alter table public.achados    add column if not exists orientacao   text;
alter table public.validacoes drop constraint if exists validacoes_equipe_id_empresa_id_competencia_key;

-- Status e tipos unificados (Impedimento e Cancelada em todos os módulos; Processual no lugar de Administrativo).
-- Primeiro os valores antigos são convertidos, depois as regras (CHECK) são recriadas.
-- o gatilho antigo escrevia em aprovado_em; sai antes da coluna ser renomeada
drop trigger if exists definir_aprovado_em on public.validacoes;
do $$
begin
  if exists (select 1 from information_schema.columns
             where table_schema = 'public' and table_name = 'validacoes' and column_name = 'aprovado_em') then
    alter table public.validacoes rename column aprovado_em to concluida_em;
  end if;
end $$;
alter table public.validacoes add column if not exists concluida_em timestamptz;

alter table public.tarefas  drop constraint if exists tarefas_tipo_check;
alter table public.tarefas  drop constraint if exists tarefas_status_check;
update public.tarefas set tipo = 'processual' where tipo = 'administrativo';
alter table public.tarefas  add  constraint tarefas_tipo_check   check (tipo in ('operacional','estrategico','processual'));
alter table public.tarefas  add  constraint tarefas_status_check check (status in ('pendente','andamento','impedimento','concluida','cancelada'));

alter table public.validacoes drop constraint if exists validacoes_status_check;
update public.validacoes set status = case status when 'revisao' then 'andamento' when 'aprovado' then 'concluida'
                                                  when 'reprovado' then 'impedimento' else status end
 where status in ('revisao','aprovado','reprovado');
alter table public.validacoes add constraint validacoes_status_check check (status in ('pendente','andamento','impedimento','concluida','cancelada'));

alter table public.achados drop constraint if exists achados_tipo_check;
alter table public.achados drop constraint if exists achados_status_check;
update public.achados set tipo = 'processual' where tipo = 'administrativo';
update public.achados set status = case status when 'revisao' then 'andamento' when 'aprovado' then 'concluida'
                                               when 'reprovado' then 'impedimento' else status end
 where status in ('revisao','aprovado','reprovado');
alter table public.achados add constraint achados_tipo_check   check (tipo in ('operacional','estrategico','processual'));
alter table public.achados add constraint achados_status_check check (status in ('pendente','andamento','impedimento','concluida','cancelada'));


-- Uma validação por empresa, competência e atividade (a mesma empresa pode ter várias atividades no mês)
create unique index if not exists validacoes_unica_idx
  on public.validacoes (equipe_id, empresa_id, competencia, atividade);

create index if not exists achados_validacao_idx  on public.achados (validacao_id);
create index if not exists achados_categoria_idx  on public.achados (equipe_id, categoria) where categoria is not null;

-- Toda equipe nova já nasce com o checklist padrão (os mesmos 5 itens do protótipo).
create or replace function private.criar_checklist_padrao()
returns trigger language plpgsql security definer set search_path = '' as $$
declare v_modelo uuid;
begin
  insert into public.checklist_modelos (equipe_id, nome, versao)
  values (new.id, 'Checklist padrão', 1) returning id into v_modelo;
  insert into public.checklist_itens (modelo_id, equipe_id, ordem, descricao)
  select v_modelo, new.id, o, d from unnest(array[
    'Notas fiscais do período conferidas',
    'Apuração de ICMS revisada',
    'Guias de recolhimento conferidas',
    'Obrigações acessórias enviadas (SPED, DCTF...)',
    'Pendências do mês anterior resolvidas'
  ]) with ordinality as t(d, o);
  update public.checklist_modelos set publicado = true where id = v_modelo;
  return new;
end $$;

create or replace function private.bloquear_item_publicado()
returns trigger language plpgsql security definer set search_path = '' as $$
declare v_modelo uuid; v_publicado boolean;
begin
  v_modelo := coalesce(new.modelo_id, old.modelo_id);
  select publicado into v_publicado from public.checklist_modelos where id = v_modelo;
  if coalesce(v_publicado, false) then
    raise exception 'Checklist já publicado: crie uma nova versão em vez de editar os itens.'
      using errcode = 'check_violation';
  end if;
  return coalesce(new, old);
end $$;

-- Nova validação: escolhe o checklist ativo mais recente da equipe (se não
-- informado) e já cria as linhas de itens a marcar.
create or replace function private.preparar_validacao()
returns trigger language plpgsql security definer set search_path = '' as $$
begin
  if new.modelo_id is null then
    select id into new.modelo_id from public.checklist_modelos
    where equipe_id = new.equipe_id and ativo and publicado
    order by versao desc, criado_em desc limit 1;
  end if;
  return new;
end $$;

create or replace function private.criar_itens_validacao()
returns trigger language plpgsql security definer set search_path = '' as $$
begin
  if not exists (select 1 from public.checklist_modelos where id = new.modelo_id and publicado) then
    raise exception 'A validação precisa usar um checklist publicado.' using errcode = 'check_violation';
  end if;
  insert into public.validacao_itens (validacao_id, item_id, equipe_id)
  select new.id, i.id, new.equipe_id from public.checklist_itens i where i.modelo_id = new.modelo_id;
  return new;
end $$;



-- ---------------------------------------------------------------------
-- 6. PROJETOS
-- ---------------------------------------------------------------------

create table if not exists public.projetos (
  id             uuid primary key default gen_random_uuid(),
  equipe_id      uuid not null references public.equipes (id) on delete cascade,
  empresa_id     uuid,
  cliente        text,                                   -- nome livre quando não há cadastro
  titulo         text not null,
  responsavel_id uuid references public.perfis (id) on delete set null,
  prazo          date,
  observacoes    text,
  cancelado_em   timestamptz,                            -- projeto cancelado (oculto até filtrar por Cancelados)
  criado_por     uuid references public.perfis (id) on delete set null default auth.uid(),
  criado_em      timestamptz not null default now(),
  atualizado_em  timestamptz not null default now(),
  unique (id, equipe_id),
  foreign key (empresa_id, equipe_id) references public.empresa_equipes (empresa_id, equipe_id)
);
create index if not exists projetos_equipe_idx on public.projetos (equipe_id, prazo);

-- Cada etapa é uma mini-tarefa: responsável, prazo e status próprios.
create table if not exists public.projeto_etapas (
  id             uuid primary key default gen_random_uuid(),
  projeto_id     uuid not null,
  equipe_id      uuid not null,
  ordem          integer not null default 0,
  nome           text not null,
  responsavel_id uuid references public.perfis (id) on delete set null,
  prazo          date,
  status         text not null default 'pendente'
                   check (status in ('pendente','andamento','concluida','cancelada')),
  atualizado_em  timestamptz not null default now(),
  foreign key (projeto_id, equipe_id) references public.projetos (id, equipe_id) on delete cascade
);
create index if not exists projeto_etapas_projeto_idx on public.projeto_etapas (projeto_id, ordem);

-- Caminho de atualização: Cancelada nas etapas e cancelamento do projeto
alter table public.projetos       add column if not exists cancelado_em timestamptz;
alter table public.projeto_etapas drop constraint if exists projeto_etapas_status_check;
alter table public.projeto_etapas add  constraint projeto_etapas_status_check check (status in ('pendente','andamento','concluida','cancelada'));

-- Anotações do projeto (a tela "Histórico"). O log estruturado fica em audit_log.
create table if not exists public.projeto_historico (
  id         uuid primary key default gen_random_uuid(),
  projeto_id uuid not null,
  equipe_id  uuid not null,
  data       date not null default current_date,
  texto      text not null,
  autor_id   uuid references public.perfis (id) on delete set null default auth.uid(),
  criado_em  timestamptz not null default now(),
  foreign key (projeto_id, equipe_id) references public.projetos (id, equipe_id) on delete cascade
);
create index if not exists projeto_historico_projeto_idx on public.projeto_historico (projeto_id, data desc);

-- Progresso e status derivados das etapas (a mesma regra da tela:
-- tudo concluído = concluido; etapa vencida não concluída = atrasado).
drop view if exists public.projetos_resumo;
create view public.projetos_resumo with (security_invoker = true) as
select p.*,
       count(e.id) filter (where e.status <> 'cancelada')  as etapas_total,
       count(e.id) filter (where e.status = 'concluida')   as etapas_concluidas,
       case when count(e.id) filter (where e.status <> 'cancelada') = 0 then 0
            else round(100.0 * count(e.id) filter (where e.status = 'concluida')
                       / count(e.id) filter (where e.status <> 'cancelada')) end as progresso_pct,
       case
         when p.cancelado_em is not null then 'cancelado'
         when count(e.id) filter (where e.status <> 'cancelada') > 0
              and count(e.id) filter (where e.status <> 'cancelada') = count(e.id) filter (where e.status = 'concluida') then 'concluido'
         when bool_or(e.status not in ('concluida','cancelada') and e.prazo < current_date) then 'atrasado'
         else 'andamento'
       end as situacao
from public.projetos p
left join public.projeto_etapas e on e.projeto_id = p.id
group by p.id;


-- ---------------------------------------------------------------------
-- 7. CALENDÁRIO
-- ---------------------------------------------------------------------

-- Eventos e tarefas da equipe no calendário.
create table if not exists public.eventos_calendario (
  id            uuid primary key default gen_random_uuid(),
  equipe_id     uuid not null references public.equipes (id) on delete cascade,
  titulo        text not null,
  tipo          text not null default 'tarefa' check (tipo in ('tarefa','evento')),
  data          date not null,
  hora          time,
  dia_inteiro   boolean not null default false,
  convidados    text[] not null default '{}',
  local         text,
  descricao     text,
  notificar     text not null default '15min'
                  check (notificar in ('nenhuma','no_horario','15min','1h','1d')),
  tarefa_id     uuid,
  criado_por    uuid references public.perfis (id) on delete set null default auth.uid(),
  criado_em     timestamptz not null default now(),
  atualizado_em timestamptz not null default now(),
  check (not dia_inteiro or hora is null),
  foreign key (tarefa_id, equipe_id) references public.tarefas (id, equipe_id) on delete set null (tarefa_id)
);
create index if not exists eventos_equipe_data_idx on public.eventos_calendario (equipe_id, data);

-- Registro de cada execução do job que lê SEFAZ-AM / Receita Federal.
create table if not exists public.obrigacoes_ingestoes (
  id               uuid primary key default gen_random_uuid(),
  fonte            text not null,
  iniciado_em      timestamptz not null default now(),
  finalizado_em    timestamptz,
  status           text not null default 'executando' check (status in ('executando','ok','erro')),
  registros_novos  integer not null default 0,
  registros_alterados integer not null default 0,
  erro             text
);

-- Calendário oficial. Catálogo global (não pertence a uma equipe): o job grava
-- como 'rascunho' e só vira 'aprovado' — e aparece para todos — depois que um
-- gestor fiscal revisa. Mudança de prazo = nova versão (a anterior fica
-- 'substituido'), nunca sobrescrita.
create table if not exists public.obrigacoes_oficiais (
  id            uuid primary key default gen_random_uuid(),
  titulo        text not null,
  orgao         text not null,                           -- 'RFB', 'SEFAZ-AM', 'Prefeitura de Manaus'...
  esfera        text not null check (esfera in ('federal','estadual','municipal')),
  uf            char(2),                                 -- null = nacional
  municipio     text,                                    -- null = todos
  regimes       text[],                                  -- null = todos os regimes
  competencia   date,
  vencimento    date not null,
  descricao     text,
  fonte_url     text,
  versao        integer not null default 1,
  status        text not null default 'rascunho'
                  check (status in ('rascunho','aprovado','substituido','rejeitado')),
  substitui_id  uuid references public.obrigacoes_oficiais (id) on delete set null,
  ingestao_id   uuid references public.obrigacoes_ingestoes (id) on delete set null,
  aprovado_por  uuid references public.perfis (id) on delete set null,
  aprovado_em   timestamptz,
  criado_em     timestamptz not null default now(),
  unique (orgao, titulo, vencimento, versao)
);
create index if not exists obrigacoes_status_venc_idx on public.obrigacoes_oficiais (status, vencimento);

-- Obrigações aprovadas que se aplicam a uma empresa (pelo perfil fiscal dela).
-- SECURITY INVOKER: respeita a RLS de quem chama.
create or replace function public.obrigacoes_da_empresa(p_empresa uuid)
returns setof public.obrigacoes_oficiais
language sql stable security invoker as $$
  select o.*
  from public.obrigacoes_oficiais o
  join public.empresas e on e.id = p_empresa
  where o.status = 'aprovado'
    and (o.uf is null or o.uf = e.uf)
    and (o.municipio is null or lower(o.municipio) = lower(e.municipio))
    and (o.regimes is null or e.regime_tributario = any (o.regimes))
$$;


-- ---------------------------------------------------------------------
-- 8. NOTIFICAÇÕES (o sino)
-- ---------------------------------------------------------------------
-- Quem cria são os jobs/serviços (service_role) e funções do banco; o usuário
-- só lê as suas e marca como lidas. dedupe_key evita alerta repetido do mesmo
-- fato (ex.: 'prazo:tarefa:<id>:2026-10-12').

create table if not exists public.notificacoes (
  id           uuid primary key default gen_random_uuid(),
  usuario_id   uuid not null references public.perfis (id) on delete cascade,
  equipe_id    uuid references public.equipes (id) on delete cascade,
  tipo         text not null check (tipo in ('tarefa','achado','fiscal','projeto')),
  texto        text not null,
  href         text,                                     -- ex.: 'tarefas.html'
  entidade     text,
  entidade_id  uuid,
  dedupe_key   text,
  lida_em      timestamptz,
  criado_em    timestamptz not null default now()
);
create unique index if not exists notificacoes_dedupe_idx on public.notificacoes (usuario_id, dedupe_key) where dedupe_key is not null;
create index if not exists notificacoes_usuario_idx on public.notificacoes (usuario_id, criado_em desc);
create index if not exists notificacoes_nao_lidas_idx on public.notificacoes (usuario_id) where lida_em is null;


-- ---------------------------------------------------------------------
-- 8b. CONHECIMENTO, MAPEAMENTO FISCAL E RELATÓRIOS DIÁRIOS
-- ---------------------------------------------------------------------

-- Responsável e executor da empresa: de onde o app deduz "quem errou".
alter table public.empresas add column if not exists responsavel_id uuid references public.perfis (id) on delete set null;
alter table public.empresas add column if not exists executor_id    uuid references public.perfis (id) on delete set null;

-- Validações: justificativa (obrigatória para encerrar o mês se não concluída),
-- retificadora (aponta a original, que nunca é alterada) e datas.
alter table public.validacoes add column if not exists justificativa text;
alter table public.validacoes add column if not exists retifica_arquivo_id uuid;   -- FK abaixo, depois de validacao_arquivos
alter table public.validacoes add column if not exists retifica_item_ref   text;   -- item do arquivo que está sendo refeito

-- Catálogo de categorias de problema, montado pela experiência da equipe.
-- Vale para as validações e para o mapeamento fiscal; nova categoria vira opção padrão.
create table if not exists public.categorias_problema (
  id          uuid primary key default gen_random_uuid(),
  equipe_id   uuid not null references public.equipes (id) on delete cascade,
  nome        text not null check (length(btrim(nome)) > 0),
  criado_por  uuid references public.perfis (id) on delete set null default auth.uid(),
  criado_em   timestamptz not null default now(),
  unique (id, equipe_id)
);
create unique index if not exists categorias_problema_nome_idx on public.categorias_problema (equipe_id, lower(btrim(nome)));

-- Virada de mês: uma linha por empresa e competência, com a foto da validação
-- (itens, pontos, justificativas). Imutável: o app só insere e lê.
create table if not exists public.validacao_arquivos (
  id            uuid primary key default gen_random_uuid(),
  equipe_id     uuid not null references public.equipes (id) on delete cascade,
  empresa_id    uuid not null,
  competencia   date not null check (extract(day from competencia) = 1),
  resumo        jsonb not null,        -- contagem por status, analistas
  itens         jsonb not null,        -- validações do mês com status, justificativa, pontos, datas
  encerrado_em  timestamptz not null default now(),
  encerrado_por uuid references public.perfis (id) on delete set null default auth.uid(),
  unique (id, equipe_id),
  unique (equipe_id, empresa_id, competencia),
  foreign key (empresa_id, equipe_id) references public.empresa_equipes (empresa_id, equipe_id)
);
create index if not exists validacao_arquivos_comp_idx on public.validacao_arquivos (equipe_id, competencia desc);

do $$ begin
  if not exists (select 1 from pg_constraint where conname = 'validacoes_retifica_arquivo_fk') then
    alter table public.validacoes add constraint validacoes_retifica_arquivo_fk
      foreign key (retifica_arquivo_id) references public.validacao_arquivos (id) on delete set null;
  end if;
end $$;

create or replace function private.bloquear_alteracao_arquivo() returns trigger
language plpgsql as $$
begin
  raise exception 'Arquivo de virada de mês não pode ser alterado nem apagado (use uma retificadora).';
end $$;
drop trigger if exists arquivo_imutavel on public.validacao_arquivos;
create trigger arquivo_imutavel before update or delete on public.validacao_arquivos
  for each row execute function private.bloquear_alteracao_arquivo();

-- Mapeamento fiscal: problemas por empresa, para a inteligência gerencial.
create table if not exists public.mapeamento_fiscal (
  id            uuid primary key default gen_random_uuid(),
  equipe_id     uuid not null references public.equipes (id) on delete cascade,
  empresa_id    uuid not null,
  categoria_id  uuid,                                    -- tipo do problema
  problema      text not null,
  complexidade  text not null default 'normal' check (complexidade in ('critica','alta','normal','baixa')),  -- baixa = "Melhoria"
  status        text not null default 'pendente' check (status in ('pendente','andamento','impedimento','concluida','cancelada')),
  prazo         date,
  responsavel_id uuid references public.perfis (id) on delete set null,   -- copiado do cadastro da empresa
  executor_id    uuid references public.perfis (id) on delete set null,   -- origem do erro, copiado do cadastro
  contexto      text,                                    -- o que aconteceu, como e o que precisa ser feito
  concluido_em  timestamptz,
  criado_por    uuid references public.perfis (id) on delete set null default auth.uid(),
  criado_em     timestamptz not null default now(),
  atualizado_em timestamptz not null default now(),
  unique (id, equipe_id),
  foreign key (empresa_id, equipe_id)   references public.empresa_equipes (empresa_id, equipe_id),
  foreign key (categoria_id, equipe_id) references public.categorias_problema (id, equipe_id)
);
create index if not exists mapeamento_fiscal_idx on public.mapeamento_fiscal (equipe_id, status, prazo);
create index if not exists mapeamento_fiscal_empresa_idx on public.mapeamento_fiscal (equipe_id, empresa_id);

-- Relatórios do início (08:00) e do fim (17:00) do dia, gerados por rotina
-- agendada (Fase 3) ou manualmente. O PDF é refeito a partir de `conteudo`.
create table if not exists public.relatorios_diarios (
  id          uuid primary key default gen_random_uuid(),
  equipe_id   uuid not null references public.equipes (id) on delete cascade,
  tipo        text not null check (tipo in ('inicio','fim')),
  data        date not null,
  origem      text not null default 'agendado' check (origem in ('agendado','manual')),
  resumo      jsonb not null,
  conteudo    jsonb not null,
  gerado_em   timestamptz not null default now(),
  gerado_por  uuid references public.perfis (id) on delete set null,
  unique (id, equipe_id)
);
create index if not exists relatorios_diarios_idx on public.relatorios_diarios (equipe_id, data desc, tipo);


-- ---------------------------------------------------------------------
-- 9. RLS
-- ---------------------------------------------------------------------

-- Padrão para tabelas com equipe_id: leitura para qualquer membro (inclui
-- auditor); escrita/exclusão por papéis informados. O WITH CHECK também vale no
-- UPDATE, então ninguém "move" uma linha para uma equipe da qual não faz parte.
create or replace procedure private.aplicar_rls_equipe(
  p_tabela text, p_escrita text[], p_exclusao text[])
language plpgsql as $$
begin
  execute format('alter table public.%I enable row level security', p_tabela);
  execute format('drop policy if exists %I on public.%I', p_tabela || '_select', p_tabela);
  execute format('drop policy if exists %I on public.%I', p_tabela || '_insert', p_tabela);
  execute format('drop policy if exists %I on public.%I', p_tabela || '_update', p_tabela);
  execute format('drop policy if exists %I on public.%I', p_tabela || '_delete', p_tabela);
  execute format('create policy %I on public.%I for select to authenticated using (private.eh_membro(equipe_id))',
                 p_tabela || '_select', p_tabela);
  execute format('create policy %I on public.%I for insert to authenticated with check (private.tem_papel(equipe_id, %L::text[]))',
                 p_tabela || '_insert', p_tabela, p_escrita);
  execute format('create policy %I on public.%I for update to authenticated using (private.tem_papel(equipe_id, %L::text[])) with check (private.tem_papel(equipe_id, %L::text[]))',
                 p_tabela || '_update', p_tabela, p_escrita, p_escrita);
  execute format('create policy %I on public.%I for delete to authenticated using (private.tem_papel(equipe_id, %L::text[]))',
                 p_tabela || '_delete', p_tabela, p_exclusao);
end $$;
revoke all on procedure private.aplicar_rls_equipe(text, text[], text[]) from public;

--                                tabela               escrita                                   exclusão
call private.aplicar_rls_equipe('tarefas',             array['gestor_fiscal','analista'],           array['gestor_fiscal']);
call private.aplicar_rls_equipe('projetos',            array['gestor_fiscal','analista'],           array['gestor_fiscal']);
call private.aplicar_rls_equipe('projeto_etapas',      array['gestor_fiscal','analista'],           array['gestor_fiscal','analista']);
call private.aplicar_rls_equipe('projeto_historico',   array['gestor_fiscal','analista'],           array['gestor_fiscal']);
call private.aplicar_rls_equipe('eventos_calendario',  array['gestor_fiscal','analista'],           array['gestor_fiscal','analista']);
call private.aplicar_rls_equipe('validacoes',          array['gestor_fiscal','analista','revisor'], array['gestor_fiscal']);
call private.aplicar_rls_equipe('validacao_itens',     array['gestor_fiscal','analista','revisor'], array['gestor_fiscal']);
call private.aplicar_rls_equipe('achados',             array['gestor_fiscal','analista','revisor'], array['gestor_fiscal']);
call private.aplicar_rls_equipe('checklist_modelos',   array['gestor_fiscal'],                      array['gestor_fiscal']);
call private.aplicar_rls_equipe('checklist_itens',     array['gestor_fiscal'],                      array['gestor_fiscal']);
call private.aplicar_rls_equipe('categorias_problema', array['gestor_fiscal','analista','revisor'], array['gestor_fiscal']);
call private.aplicar_rls_equipe('validacao_arquivos',  array['gestor_fiscal','analista','revisor'], array['gestor_fiscal']);  -- imutável por trigger
call private.aplicar_rls_equipe('mapeamento_fiscal',   array['gestor_fiscal','analista','revisor'], array['gestor_fiscal']);
call private.aplicar_rls_equipe('relatorios_diarios',  array['gestor_fiscal','analista','revisor'], array['gestor_fiscal']);

-- perfis -----------------------------------------------------------------
alter table public.perfis enable row level security;
drop policy if exists perfis_select on public.perfis;
drop policy if exists perfis_update on public.perfis;
create policy perfis_select on public.perfis for select to authenticated
  using (id = auth.uid() or private.eh_admin() or private.compartilham_equipe(id));
create policy perfis_update on public.perfis for update to authenticated
  using (id = auth.uid()) with check (id = auth.uid());
-- Sem policy de INSERT/DELETE: o perfil nasce pelo trigger do Auth.

-- equipes / membros_equipe -----------------------------------------------
alter table public.equipes enable row level security;
drop policy if exists equipes_select on public.equipes;
drop policy if exists equipes_write  on public.equipes;
create policy equipes_select on public.equipes for select to authenticated using (private.eh_membro(id));
create policy equipes_write  on public.equipes for all    to authenticated using (private.eh_admin()) with check (private.eh_admin());

alter table public.membros_equipe enable row level security;
drop policy if exists membros_select on public.membros_equipe;
drop policy if exists membros_write  on public.membros_equipe;
create policy membros_select on public.membros_equipe for select to authenticated
  using (usuario_id = auth.uid() or private.tem_papel(equipe_id, array['gestor_fiscal']));
create policy membros_write  on public.membros_equipe for all to authenticated
  using (private.tem_papel(equipe_id, array['gestor_fiscal']))
  with check (private.tem_papel(equipe_id, array['gestor_fiscal']));

-- empresas ---------------------------------------------------------------
alter table public.empresas enable row level security;
drop policy if exists empresas_select on public.empresas;
drop policy if exists empresas_insert on public.empresas;
drop policy if exists empresas_update on public.empresas;
drop policy if exists empresas_delete on public.empresas;
create policy empresas_select on public.empresas for select to authenticated
  using (private.pode_ver_empresa(id) or (criado_por = auth.uid() and private.sem_vinculo(id)));
create policy empresas_insert on public.empresas for insert to authenticated
  with check (criado_por = auth.uid()
              and private.tem_papel_em_alguma_equipe(array['gestor_fiscal','analista']));
create policy empresas_update on public.empresas for update to authenticated
  using (private.pode_editar_empresa(id) or (criado_por = auth.uid() and private.sem_vinculo(id)))
  with check (private.pode_editar_empresa(id) or (criado_por = auth.uid() and private.sem_vinculo(id)));
create policy empresas_delete on public.empresas for delete to authenticated
  using (private.eh_admin());

alter table public.empresa_equipes enable row level security;
drop policy if exists empresa_equipes_select on public.empresa_equipes;
drop policy if exists empresa_equipes_insert on public.empresa_equipes;
drop policy if exists empresa_equipes_delete on public.empresa_equipes;
create policy empresa_equipes_select on public.empresa_equipes for select to authenticated
  using (private.eh_membro(equipe_id));
-- Vincular exige já enxergar a empresa (ou tê-la acabado de criar): ninguém
-- "puxa" para a sua equipe uma empresa de outra só conhecendo o id.
create policy empresa_equipes_insert on public.empresa_equipes for insert to authenticated
  with check (private.tem_papel(equipe_id, array['gestor_fiscal','analista'])
              and (private.pode_ver_empresa(empresa_id) or private.criada_por_mim_sem_vinculo(empresa_id)));
create policy empresa_equipes_delete on public.empresa_equipes for delete to authenticated
  using (private.tem_papel(equipe_id, array['gestor_fiscal']));

alter table public.inscricoes_estaduais enable row level security;
drop policy if exists inscricoes_select on public.inscricoes_estaduais;
drop policy if exists inscricoes_write  on public.inscricoes_estaduais;
create policy inscricoes_select on public.inscricoes_estaduais for select to authenticated
  using (private.pode_ver_empresa(empresa_id) or private.criada_por_mim_sem_vinculo(empresa_id));
create policy inscricoes_write on public.inscricoes_estaduais for all to authenticated
  using (private.pode_editar_empresa(empresa_id) or private.criada_por_mim_sem_vinculo(empresa_id))
  with check (private.pode_editar_empresa(empresa_id) or private.criada_por_mim_sem_vinculo(empresa_id));

-- audit_log: só leitura (gestor fiscal e auditor da equipe; administrador vê tudo).
alter table public.audit_log enable row level security;
drop policy if exists audit_select on public.audit_log;
create policy audit_select on public.audit_log for select to authenticated
  using (private.eh_admin()
         or (equipe_id is not null and private.tem_papel(equipe_id, array['gestor_fiscal','auditor'])));

-- calendário oficial -----------------------------------------------------
alter table public.obrigacoes_oficiais enable row level security;
drop policy if exists obrigacoes_select on public.obrigacoes_oficiais;
drop policy if exists obrigacoes_update on public.obrigacoes_oficiais;
create policy obrigacoes_select on public.obrigacoes_oficiais for select to authenticated
  using (status = 'aprovado'
         or private.tem_papel_em_alguma_equipe(array['gestor_fiscal']));
-- Aprovar/rejeitar: gestor fiscal de qualquer equipe (cada analista, gestor da sua, também revisa). Inserir rascunhos: só o job (service_role).
create policy obrigacoes_update on public.obrigacoes_oficiais for update to authenticated
  using (private.tem_papel_em_alguma_equipe(array['gestor_fiscal']))
  with check (private.tem_papel_em_alguma_equipe(array['gestor_fiscal']));

alter table public.obrigacoes_ingestoes enable row level security;
drop policy if exists ingestoes_select on public.obrigacoes_ingestoes;
create policy ingestoes_select on public.obrigacoes_ingestoes for select to authenticated
  using (private.tem_papel_em_alguma_equipe(array['gestor_fiscal']));

-- notificações -----------------------------------------------------------
alter table public.notificacoes enable row level security;
drop policy if exists notificacoes_select on public.notificacoes;
drop policy if exists notificacoes_update on public.notificacoes;
create policy notificacoes_select on public.notificacoes for select to authenticated
  using (usuario_id = auth.uid());
create policy notificacoes_update on public.notificacoes for update to authenticated
  using (usuario_id = auth.uid()) with check (usuario_id = auth.uid());


-- ---------------------------------------------------------------------
-- 10. TRIGGERS
-- ---------------------------------------------------------------------

-- atualizado_em automático
do $$
declare t text;
begin
  foreach t in array array['perfis','equipes','empresas','tarefas','checklist_modelos','validacoes',
                           'achados','projetos','projeto_etapas','eventos_calendario','mapeamento_fiscal']
  loop
    execute format('drop trigger if exists set_atualizado_em on public.%I', t);
    execute format('create trigger set_atualizado_em before update on public.%I for each row execute function private.set_atualizado_em()', t);
  end loop;
end $$;

-- auditoria
do $$
declare t text;
begin
  foreach t in array array['membros_equipe','empresas','empresa_equipes','inscricoes_estaduais','tarefas',
                           'checklist_modelos','validacoes','achados','projetos','projeto_etapas',
                           'projeto_historico','eventos_calendario','obrigacoes_oficiais','mapeamento_fiscal','categorias_problema']
  loop
    execute format('drop trigger if exists auditoria on public.%I', t);
    execute format('create trigger auditoria after insert or update or delete on public.%I for each row execute function private.registrar_auditoria()', t);
  end loop;
end $$;

drop trigger if exists definir_concluida_em on public.tarefas;
create trigger definir_concluida_em before insert or update on public.tarefas
  for each row execute function private.definir_concluida_em();

drop trigger if exists definir_aprovado_em on public.validacoes;
drop function if exists private.definir_aprovado_em();
drop trigger if exists definir_concluida_em on public.validacoes;
create trigger definir_concluida_em before insert or update on public.validacoes
  for each row execute function private.definir_concluida_em();

drop trigger if exists preparar_validacao on public.validacoes;
create trigger preparar_validacao before insert on public.validacoes
  for each row execute function private.preparar_validacao();

drop trigger if exists criar_itens_validacao on public.validacoes;
create trigger criar_itens_validacao after insert on public.validacoes
  for each row execute function private.criar_itens_validacao();

drop trigger if exists bloquear_item_publicado on public.checklist_itens;
create trigger bloquear_item_publicado before insert or update or delete on public.checklist_itens
  for each row execute function private.bloquear_item_publicado();

drop trigger if exists criar_checklist_padrao on public.equipes;
create trigger criar_checklist_padrao after insert on public.equipes
  for each row execute function private.criar_checklist_padrao();


-- ---------------------------------------------------------------------
-- 11. PERMISSÕES DE TABELA
-- ---------------------------------------------------------------------
-- Visitante (anon) não toca em nada. Autenticado só passa pelo que a RLS libera;
-- aqui apertamos colunas e operações que a RLS sozinha não consegue limitar.

revoke all on all tables in schema public from anon;
revoke all on all sequences in schema public from anon;
alter default privileges in schema public revoke all on tables from anon;
grant select, insert, update, delete on all tables in schema public to authenticated;
grant all on all tables in schema public to service_role;

-- perfil: o usuário só edita o próprio nome (administrador/ativo mudam pelo painel
-- do Supabase ou service_role, nunca pelo navegador).
revoke update on public.perfis from authenticated;
grant  update (nome) on public.perfis to authenticated;
revoke insert, delete on public.perfis from authenticated;

-- audit_log é somente leitura para o app; quem grava é o trigger.
revoke insert, update, delete on public.audit_log from authenticated;

-- notificações: o usuário só marca como lida.
revoke insert, delete on public.notificacoes from authenticated;
revoke update on public.notificacoes from authenticated;
grant  update (lida_em) on public.notificacoes to authenticated;

-- calendário oficial: o app só aprova/rejeita; conteúdo vem do job.
revoke insert, delete on public.obrigacoes_oficiais from authenticated;
revoke update on public.obrigacoes_oficiais from authenticated;
grant  update (status, aprovado_por, aprovado_em) on public.obrigacoes_oficiais to authenticated;
revoke insert, update, delete on public.obrigacoes_ingestoes from authenticated;

-- as funções de permissão precisam ser chamáveis pelas policies
grant execute on all functions in schema private to authenticated, service_role;
revoke execute on procedure private.aplicar_rls_equipe(text, text[], text[]) from authenticated, service_role;
grant execute on all functions in schema public to authenticated, service_role;


-- ---------------------------------------------------------------------
-- PRIMEIRO ACESSO (rodar uma vez, depois de criar o seu usuário em
-- Authentication → Users). Troque o e-mail e descomente:
--
--   update public.perfis set administrador = true where email = 'SEU_EMAIL_AQUI';
--
--   with e as (insert into public.equipes (nome) values ('Fiscal') returning id)
--   insert into public.membros_equipe (equipe_id, usuario_id, papel)
--   select e.id, p.id, papel
--   from e, public.perfis p, unnest(array['gestor_fiscal','analista']) as papel
--   where p.email = 'SEU_EMAIL_AQUI';
-- ---------------------------------------------------------------------


-- ---------------------------------------------------------------------
-- 12. E-MAILS ENVIADOS (log + limite por hora da Edge Function enviar-email)
-- ---------------------------------------------------------------------
-- A função roda com o login do usuário: ele só grava/lê os próprios envios.
-- O corpo do e-mail NÃO é guardado, só destinatários, assunto e a entidade (tarefa/validação).

create table if not exists public.emails_enviados (
  id          uuid primary key default gen_random_uuid(),
  usuario_id  uuid not null default auth.uid() references public.perfis (id) on delete cascade,
  para        text[] not null,
  assunto     text not null,
  entidade    text,
  entidade_id text,
  status      text not null check (status in ('enviado','erro')),
  erro        text,
  criado_em   timestamptz not null default now()
);
create index if not exists emails_enviados_usuario_idx on public.emails_enviados (usuario_id, criado_em desc);

alter table public.emails_enviados enable row level security;
drop policy if exists emails_select on public.emails_enviados;
drop policy if exists emails_insert on public.emails_enviados;
create policy emails_select on public.emails_enviados for select to authenticated
  using (usuario_id = auth.uid() or private.eh_admin());
create policy emails_insert on public.emails_enviados for insert to authenticated
  with check (usuario_id = auth.uid());

revoke all on public.emails_enviados from anon, authenticated;
grant select, insert on public.emails_enviados to authenticated;
grant all on public.emails_enviados to service_role;


-- ---------------------------------------------------------------------
-- 13. INTEGRAÇÃO COM O AM PRO (Edge Function ampro-integration)
-- ---------------------------------------------------------------------
-- O AM PRO (rede interna) chama a função pela internet com UMA credencial de serviço
-- (Authorization: Bearer ...), cujo hash fica em ampro_chaves junto com as equipes que ela
-- pode escrever. A função roda com service_role: só ela grava aqui.
-- O espelho pertence à equipe do snapshot (team.id). A RLS mostra ao usuário do Tax Manager
-- só o espelho das equipes dele (administrador/gestor vê todas). Nada é excluído automaticamente.

-- 13.1 Equipes do AM PRO -> equipes do Tax Manager.
create table if not exists public.ampro_equipes (
  ampro_id  text primary key,                       -- 'fiscal', 'omega', 'beta'
  equipe_id uuid not null unique references public.equipes (id) on delete cascade
);
insert into public.ampro_equipes (ampro_id, equipe_id)
select m.ampro_id, e.id
from (values ('fiscal', 'Equipe Alpha'), ('omega', 'Equipe Omega'), ('beta', 'Equipe Beta')) as m (ampro_id, nome)
join public.equipes e on e.nome = m.nome
on conflict (ampro_id) do nothing;

-- 13.2 Credencial de serviço (só o hash SHA-256; o segredo aparece UMA vez ao ser criado).
create table if not exists public.ampro_chaves (
  id         uuid primary key default gen_random_uuid(),
  rotulo     text not null default 'AM PRO',
  hash       text not null unique,
  equipes    text[] not null default array['fiscal','omega','beta'],   -- equipes que ela pode escrever
  ativa      boolean not null default true,
  criada_em  timestamptz not null default now(),
  ultimo_uso timestamptz
);

-- 13.3 Espelho operacional (empresas por equipe; obrigações por equipe + ciclo).
create table if not exists public.ampro_empresas (
  equipe_id          uuid not null references public.equipes (id) on delete cascade,
  externo_id         text not null,                 -- companyId no AM PRO
  nome               text not null default '',
  nome_exibicao      text not null default '',
  cnpj               text not null default '',
  uf                 text not null default '',
  inscricao_estadual text not null default '',
  codigo_alterdata   text not null default '',
  tributacao         text not null default '',
  regime             text not null default '',
  ativa              boolean not null default true,
  responsavel        text not null default '',
  atualizado_origem  timestamptz,
  recebido_em        timestamptz not null default now(),
  primary key (equipe_id, externo_id)
);
create index if not exists ampro_empresas_cnpj_idx on public.ampro_empresas (cnpj);

create table if not exists public.ampro_obrigacoes (
  equipe_id          uuid not null references public.equipes (id) on delete cascade,
  ciclo              text not null check (ciclo ~ '^\d{4}-(0[1-9]|1[0-2])$'),   -- competência do snapshot
  externo_id         text not null,                 -- itemId no AM PRO
  empresa_externo_id text not null,
  tarefa_chave       text not null default '',
  tarefa_nome        text not null default '',
  competencia        text not null default '',      -- competência da obrigação (pode ser retroativa)
  responsavel        text not null default '',
  executor           text not null default '',
  executor_usuario   text,
  executor_equipe    text,
  status             text not null check (status in ('pending','in_progress','review','done','impediment','not_applicable')),
  status_rotulo      text not null default '',
  vencimento         date,                          -- nulo = sem prazo na origem
  atualizado_origem  timestamptz,
  recebido_em        timestamptz not null default now(),
  primary key (equipe_id, ciclo, externo_id)
);
create index if not exists ampro_obrigacoes_venc_idx on public.ampro_obrigacoes (equipe_id, ciclo, vencimento);

-- 13.4 Recibos (idempotência) e versão do cadastro de empresas já aplicada por equipe.
create table if not exists public.ampro_recibos (
  equipe_id       uuid not null references public.equipes (id) on delete cascade,
  competencia     text not null,
  revisao         text not null,
  empresas_versao timestamptz not null,
  ciclo_versao    timestamptz not null,
  empresas        integer not null,
  obrigacoes      integer not null,
  aceito_em       timestamptz not null default now(),
  primary key (equipe_id, competencia, revisao)
);
create table if not exists public.ampro_estado_equipe (
  equipe_id       uuid primary key references public.equipes (id) on delete cascade,
  empresas_versao timestamptz not null
);

create table if not exists public.ampro_log (
  id         bigint generated always as identity primary key,
  chave_id   uuid references public.ampro_chaves (id) on delete set null,
  operacao   text not null,                         -- 'mirror' ou 'calendar'
  equipe     text,                                  -- team.id do AM PRO, quando houver
  itens      integer not null default 0,
  http       integer not null,
  criado_em  timestamptz not null default now()
);
create index if not exists ampro_log_chave_idx on public.ampro_log (chave_id, criado_em desc);
-- O log guarda só contagens e códigos: nunca o corpo, a credencial ou anexos.

do $$
declare t text;
begin
  foreach t in array array['ampro_equipes','ampro_chaves','ampro_empresas','ampro_obrigacoes','ampro_recibos','ampro_estado_equipe','ampro_log'] loop
    execute format('alter table public.%I enable row level security', t);
    execute format('revoke all on public.%I from anon, authenticated', t);
    execute format('grant all on public.%I to service_role', t);
  end loop;
end $$;

grant select on public.ampro_empresas, public.ampro_obrigacoes, public.ampro_recibos, public.ampro_log to authenticated;

-- Cada analista lê o espelho da própria equipe; administrador lê todas (private.eh_membro inclui o admin).
drop policy if exists ampro_empresas_select on public.ampro_empresas;
create policy ampro_empresas_select on public.ampro_empresas for select to authenticated
  using (private.eh_membro(equipe_id));
drop policy if exists ampro_obrigacoes_select on public.ampro_obrigacoes;
create policy ampro_obrigacoes_select on public.ampro_obrigacoes for select to authenticated
  using (private.eh_membro(equipe_id));
drop policy if exists ampro_recibos_select on public.ampro_recibos;
create policy ampro_recibos_select on public.ampro_recibos for select to authenticated
  using (private.eh_membro(equipe_id));
drop policy if exists ampro_log_select on public.ampro_log;
create policy ampro_log_select on public.ampro_log for select to authenticated
  using (private.eh_admin());

-- 13.5 Aplicar um snapshot em UMA transação (chamada só pela Edge Function, com service_role).
-- Recebe o corpo já validado. Retorna {status: aceito | duplicado | desatualizado | sem_equipe, ...}.
create or replace function public.ampro_aplicar_espelho(p jsonb)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare
  v_equipe uuid;
  v_comp   text        := p ->> 'competence';
  v_rev    text        := p ->> 'revision';
  v_cv     timestamptz := (p ->> 'companies_version')::timestamptz;
  v_yv     timestamptz := (p ->> 'cycle_version')::timestamptz;
  v_ult    timestamptz;
  v_est    timestamptz;
  v_ne     integer;
  v_no     integer;
begin
  select a.equipe_id into v_equipe from public.ampro_equipes a where a.ampro_id = p ->> 'team_id';
  if v_equipe is null then return jsonb_build_object('status', 'sem_equipe'); end if;

  -- Uma gravação por vez em cada equipe (o cadastro de empresas é compartilhado entre competências).
  perform pg_advisory_xact_lock(hashtextextended('ampro:' || v_equipe::text, 0));

  if exists (select 1 from public.ampro_recibos r where r.equipe_id = v_equipe and r.competencia = v_comp and r.revisao = v_rev) then
    return jsonb_build_object('status', 'duplicado');
  end if;

  select max(r.ciclo_versao) into v_ult from public.ampro_recibos r where r.equipe_id = v_equipe and r.competencia = v_comp;
  select s.empresas_versao into v_est from public.ampro_estado_equipe s where s.equipe_id = v_equipe;
  if (v_ult is not null and v_yv < v_ult) or (v_est is not null and v_cv < v_est) then
    return jsonb_build_object('status', 'desatualizado');
  end if;

  insert into public.ampro_empresas as t (equipe_id, externo_id, nome, nome_exibicao, cnpj, uf, inscricao_estadual,
      codigo_alterdata, tributacao, regime, ativa, responsavel, atualizado_origem)
  select v_equipe, e ->> 'id', coalesce(e ->> 'name', ''), coalesce(e ->> 'displayName', ''), coalesce(e ->> 'cnpj', ''), coalesce(e ->> 'state', ''), coalesce(e ->> 'stateRegistration', ''),
         coalesce(e ->> 'alterdataCode', ''), coalesce(e ->> 'taxation', ''), coalesce(e ->> 'regime', ''), coalesce((e ->> 'active')::boolean, true), coalesce(e ->> 'responsible', ''),
         nullif(e ->> 'updatedAt', '')::timestamptz
  from jsonb_array_elements(coalesce(p -> 'companies', '[]'::jsonb)) e
  on conflict (equipe_id, externo_id) do update set
      nome = excluded.nome, nome_exibicao = excluded.nome_exibicao, cnpj = excluded.cnpj, uf = excluded.uf,
      inscricao_estadual = excluded.inscricao_estadual, codigo_alterdata = excluded.codigo_alterdata,
      tributacao = excluded.tributacao, regime = excluded.regime, ativa = excluded.ativa,
      responsavel = excluded.responsavel, atualizado_origem = excluded.atualizado_origem, recebido_em = now()
    where t.atualizado_origem is null or excluded.atualizado_origem is null or excluded.atualizado_origem >= t.atualizado_origem;
  get diagnostics v_ne = row_count;

  insert into public.ampro_obrigacoes as t (equipe_id, ciclo, externo_id, empresa_externo_id, tarefa_chave, tarefa_nome,
      competencia, responsavel, executor, executor_usuario, executor_equipe, status, status_rotulo, vencimento, atualizado_origem)
  select v_equipe, v_comp, o ->> 'id', o ->> 'companyId', coalesce(o ->> 'taskKey', ''), coalesce(o ->> 'taskLabel', ''),
         coalesce(o ->> 'competence', ''), coalesce(o ->> 'responsible', ''), coalesce(o ->> 'executor', ''), o ->> 'executorUserId', o ->> 'executorTeamId',
         o ->> 'status', coalesce(o ->> 'statusLabel', ''), nullif(o ->> 'dueDate', '')::date, nullif(o ->> 'updatedAt', '')::timestamptz
  from jsonb_array_elements(coalesce(p -> 'obligations', '[]'::jsonb)) o
  on conflict (equipe_id, ciclo, externo_id) do update set
      empresa_externo_id = excluded.empresa_externo_id, tarefa_chave = excluded.tarefa_chave, tarefa_nome = excluded.tarefa_nome,
      competencia = excluded.competencia, responsavel = excluded.responsavel, executor = excluded.executor,
      executor_usuario = excluded.executor_usuario, executor_equipe = excluded.executor_equipe, status = excluded.status,
      status_rotulo = excluded.status_rotulo, vencimento = excluded.vencimento,
      atualizado_origem = excluded.atualizado_origem, recebido_em = now()
    where t.atualizado_origem is null or excluded.atualizado_origem is null or excluded.atualizado_origem >= t.atualizado_origem;
  get diagnostics v_no = row_count;

  insert into public.ampro_estado_equipe (equipe_id, empresas_versao) values (v_equipe, v_cv)
  on conflict (equipe_id) do update set empresas_versao = greatest(public.ampro_estado_equipe.empresas_versao, excluded.empresas_versao);

  insert into public.ampro_recibos (equipe_id, competencia, revisao, empresas_versao, ciclo_versao, empresas, obrigacoes)
  values (v_equipe, v_comp, v_rev, v_cv, v_yv,
          jsonb_array_length(coalesce(p -> 'companies', '[]'::jsonb)), jsonb_array_length(coalesce(p -> 'obligations', '[]'::jsonb)));

  return jsonb_build_object('status', 'aceito', 'empresas', v_ne, 'obrigacoes', v_no);
end $$;
revoke all on function public.ampro_aplicar_espelho(jsonb) from public, anon, authenticated;
grant execute on function public.ampro_aplicar_espelho(jsonb) to service_role;

-- 13.6 Criar e revogar a credencial. Rode no SQL Editor; o segredo sai UMA vez no resultado
-- (32 bytes aleatórios em base64url, 43 caracteres).
--   select * from private.criar_chave_ampro();
--   select * from private.criar_chave_ampro('AM PRO - troca de out/2026');
--   select private.revogar_chave_ampro('<chave_id>');
create or replace function private.criar_chave_ampro(p_rotulo text default 'AM PRO', p_equipes text[] default array['fiscal','omega','beta'])
returns table (chave_id uuid, equipes text[], segredo text) language plpgsql security definer set search_path = '' as $$
declare
  v_segredo text := translate(encode(extensions.gen_random_bytes(32), 'base64'), '+/=', '-_');
  v_id      uuid;
begin
  insert into public.ampro_chaves (rotulo, hash, equipes)
  values (p_rotulo, encode(extensions.digest(v_segredo, 'sha256'), 'hex'), p_equipes)
  returning id into v_id;
  return query select v_id, p_equipes, v_segredo;
end $$;

create or replace function private.revogar_chave_ampro(p_id uuid)
returns void language sql security definer set search_path = '' as $$
  update public.ampro_chaves set ativa = false where id = p_id
$$;
revoke all on function private.criar_chave_ampro(text, text[]), private.revogar_chave_ampro(uuid) from public, anon, authenticated;

-- 13.7 Indicadores do painel (dashboard). SECURITY INVOKER: quem chama só enxerga as equipes
-- permitidas pelas políticas RLS de ampro_obrigacoes (analista = a própria; gestor/admin = todas).
-- "Em risco" = não concluída/aplicável e (impedimento OU vencimento até 3 dias à frente, já vencidas inclusas).
create or replace function public.ampro_ciclos()
returns table (ciclo text) language sql stable security invoker set search_path = '' as $$
  select distinct o.ciclo from public.ampro_obrigacoes o order by o.ciclo desc
$$;

create or replace function public.ampro_resumo(p_ciclo text default null)
returns table (
  equipe_id uuid, equipe_nome text, ciclo text,
  total integer, aplicaveis integer, concluidas integer, em_andamento integer,
  impedimentos integer, vencidas integer, em_risco integer, ultima_sync timestamptz
) language sql stable security invoker set search_path = '' as $$
  with alvo as (
    select coalesce(p_ciclo, (select max(x.ciclo) from public.ampro_obrigacoes x)) as ciclo
  ), hoje as (
    select (now() at time zone 'America/Manaus')::date as d
  )
  select o.equipe_id,
         coalesce(e.nome, 'Equipe') as equipe_nome,
         o.ciclo,
         count(*)::int,
         count(*) filter (where o.status <> 'not_applicable')::int,
         count(*) filter (where o.status = 'done')::int,
         count(*) filter (where o.status in ('in_progress','review'))::int,
         count(*) filter (where o.status = 'impediment')::int,
         count(*) filter (where o.status not in ('done','not_applicable') and o.vencimento < h.d)::int,
         count(*) filter (where o.status not in ('done','not_applicable')
                            and (o.status = 'impediment' or o.vencimento <= h.d + 3))::int,
         max(o.recebido_em)
  from public.ampro_obrigacoes o
  join alvo a on a.ciclo = o.ciclo
  cross join hoje h
  left join public.equipes e on e.id = o.equipe_id
  group by o.equipe_id, e.nome, o.ciclo
  order by e.nome
$$;
revoke all on function public.ampro_ciclos(), public.ampro_resumo(text) from public, anon;
grant execute on function public.ampro_ciclos(), public.ampro_resumo(text) to authenticated;

-- 13.8 Indicadores por membro (executor) e por obrigação. SECURITY INVOKER: o RLS limita às equipes permitidas.
-- "No prazo" = concluída cuja última alteração na origem (updatedAt, fuso de Manaus) é até o vencimento;
-- o contrato do AM PRO não traz a data exata da conclusão, então é a melhor aproximação disponível.
create or replace function public.ampro_por_membro(p_ciclo text default null)
returns table (
  equipe_id uuid, equipe_nome text, membro text,
  aplicaveis integer, concluidas integer, no_prazo integer, fora_prazo integer, atrasadas integer
) language sql stable security invoker set search_path = '' as $$
  with alvo as (
    select coalesce(p_ciclo, (select max(x.ciclo) from public.ampro_obrigacoes x)) as ciclo
  ), hoje as (select (now() at time zone 'America/Manaus')::date as d)
  select o.equipe_id, coalesce(e.nome, 'Equipe'),
         coalesce(nullif(o.executor, ''), 'Sem executor'),
         count(*) filter (where o.status <> 'not_applicable')::int,
         count(*) filter (where o.status = 'done')::int,
         count(*) filter (where o.status = 'done' and o.vencimento is not null and o.atualizado_origem is not null
                            and (o.atualizado_origem at time zone 'America/Manaus')::date <= o.vencimento)::int,
         count(*) filter (where o.status = 'done' and o.vencimento is not null and o.atualizado_origem is not null
                            and (o.atualizado_origem at time zone 'America/Manaus')::date > o.vencimento)::int,
         count(*) filter (where o.status not in ('done','not_applicable') and o.vencimento < h.d)::int
  from public.ampro_obrigacoes o
  join alvo a on a.ciclo = o.ciclo
  cross join hoje h
  left join public.equipes e on e.id = o.equipe_id
  group by o.equipe_id, e.nome, 3
$$;

create or replace function public.ampro_por_obrigacao(p_ciclo text default null)
returns table (obrigacao text, aplicaveis integer, concluidas integer, em_andamento integer, atrasadas integer)
language sql stable security invoker set search_path = '' as $$
  with alvo as (
    select coalesce(p_ciclo, (select max(x.ciclo) from public.ampro_obrigacoes x)) as ciclo
  ), hoje as (select (now() at time zone 'America/Manaus')::date as d)
  select coalesce(nullif(o.tarefa_nome, ''), nullif(o.tarefa_chave, ''), 'Sem nome') as obrigacao,
         count(*) filter (where o.status <> 'not_applicable')::int,
         count(*) filter (where o.status = 'done')::int,
         count(*) filter (where o.status in ('in_progress','review'))::int,
         count(*) filter (where o.status not in ('done','not_applicable') and o.vencimento < h.d)::int
  from public.ampro_obrigacoes o
  join alvo a on a.ciclo = o.ciclo
  cross join hoje h
  group by 1
  having count(*) filter (where o.status <> 'not_applicable') > 0
  order by 2 desc, 1
$$;
revoke all on function public.ampro_por_membro(text), public.ampro_por_obrigacao(text) from public, anon;
grant execute on function public.ampro_por_membro(text), public.ampro_por_obrigacao(text) to authenticated;


-- ---------------------------------------------------------------------
-- 14. DADOS DA EQUIPE (Validações, Conhecimento, Projetos, Calendário, Categorias)
-- ---------------------------------------------------------------------
-- Uma linha por registro, guardando o registro inteiro em JSON. É o que liga as telas
-- ao banco sem mudar o formato que elas já usam. Cada equipe só enxerga as suas linhas.
--   validacoes / arquivos / mapeamento / projetos : um registro por linha (id = id do registro)
--   categorias / eventos                          : um documento por equipe (id = 'unico')
-- 'arquivos' (virada de mês) é imutável: só entra e é lido.
create table if not exists public.dados_equipe (
  equipe_id     uuid not null references public.equipes (id) on delete cascade,
  colecao       text not null check (colecao in ('validacoes','arquivos','mapeamento','projetos','categorias','eventos')),
  id            text not null check (length(id) between 1 and 80),
  dados         jsonb not null,
  criado_por    uuid references public.perfis (id) on delete set null default auth.uid(),
  criado_em     timestamptz not null default now(),
  atualizado_em timestamptz not null default now(),
  primary key (equipe_id, colecao, id)
);
create index if not exists dados_equipe_colecao_idx on public.dados_equipe (equipe_id, colecao, atualizado_em desc);

drop trigger if exists set_atualizado_em on public.dados_equipe;
create trigger set_atualizado_em before update on public.dados_equipe
  for each row execute function private.set_atualizado_em();

create or replace function private.bloquear_arquivo_equipe() returns trigger
language plpgsql as $$
begin
  if old.colecao = 'arquivos' then
    raise exception 'Arquivo de virada de mês não pode ser alterado nem apagado (use uma retificadora).';
  end if;
  return coalesce(new, old);
end $$;
drop trigger if exists arquivo_imutavel on public.dados_equipe;
create trigger arquivo_imutavel before update or delete on public.dados_equipe
  for each row execute function private.bloquear_arquivo_equipe();

alter table public.dados_equipe enable row level security;
drop policy if exists dados_equipe_select on public.dados_equipe;
drop policy if exists dados_equipe_insert on public.dados_equipe;
drop policy if exists dados_equipe_update on public.dados_equipe;
drop policy if exists dados_equipe_delete on public.dados_equipe;
create policy dados_equipe_select on public.dados_equipe for select to authenticated
  using (private.eh_membro(equipe_id));
create policy dados_equipe_insert on public.dados_equipe for insert to authenticated
  with check (private.tem_papel(equipe_id, array['gestor_fiscal','analista','revisor']));
create policy dados_equipe_update on public.dados_equipe for update to authenticated
  using (private.tem_papel(equipe_id, array['gestor_fiscal','analista','revisor']))
  with check (private.tem_papel(equipe_id, array['gestor_fiscal','analista','revisor']));
create policy dados_equipe_delete on public.dados_equipe for delete to authenticated
  using (private.tem_papel(equipe_id, array['gestor_fiscal','analista']));
revoke all on public.dados_equipe from anon;
grant select, insert, update, delete on public.dados_equipe to authenticated;
grant all on public.dados_equipe to service_role;


-- ---------------------------------------------------------------------
-- 15. MEMBROS DA EQUIPE NO AM PRO (lista de pessoas para "Delegado para" e "Membro em validação")
-- ---------------------------------------------------------------------
-- As pessoas da equipe vêm do que o AM PRO envia: executores das obrigações (sem apoio de outra equipe)
-- e responsáveis pelas empresas. Security definer só para ler o mapa de equipes (ampro_equipes, sem acesso direto);
-- o filtro private.eh_membro() em cada linha mantém cada pessoa restrita às equipes das quais faz parte.
create or replace function public.ampro_membros()
returns table (equipe_id uuid, nome text, usuario text)
language sql stable security definer set search_path = '' as $$
  select o.equipe_id, btrim(o.executor), max(o.executor_usuario)
    from public.ampro_obrigacoes o
   where btrim(o.executor) <> '' and private.eh_membro(o.equipe_id)
     and (coalesce(o.executor_equipe, '') = ''
          or o.executor_equipe = (select a.ampro_id from public.ampro_equipes a where a.equipe_id = o.equipe_id))
   group by o.equipe_id, btrim(o.executor)
  union all
  select e.equipe_id, btrim(e.responsavel), null::text
    from public.ampro_empresas e
   where e.ativa and btrim(e.responsavel) <> '' and private.eh_membro(e.equipe_id)
   group by e.equipe_id, btrim(e.responsavel)
$$;
revoke all on function public.ampro_membros() from public, anon;
grant execute on function public.ampro_membros() to authenticated;

-- Tarefas: o delegado pode ser alguém do AM PRO que não tem login no Tax Manager.
alter table public.tarefas add column if not exists delegado_nome text;


-- =============================================================================
-- 16. Atualização por solicitação (fila AM PRO): ampro_sync_requests + funções
--     Pacote do AM PRO (001-refresh-requests.sql); idempotente.
-- =============================================================================
-- Executar no Tax Manager antes de publicar refresh.ts e o painel atualizado.
-- Credencial permanece no receptor. O navegador só solicita atualização com sua própria sessão.
create table if not exists public.ampro_sync_requests (
  id uuid primary key default gen_random_uuid(),
  equipe_id uuid not null references public.equipes(id) on delete cascade,
  ampro_team text not null references public.ampro_equipes(ampro_id) on delete cascade,
  cycle_id text not null check (cycle_id ~ '^\d{4}-(0[1-9]|1[0-2])$'),
  requested_by uuid not null references public.perfis(id) on delete cascade,
  requested_at timestamptz not null default now(),
  status text not null default 'pending' check (status in ('pending','processing','done','failed')),
  attempts integer not null default 0,
  lease_id uuid, leased_by uuid references public.ampro_chaves(id), lease_until timestamptz,
  finished_at timestamptz, error_code text
);
create unique index if not exists ampro_sync_active_unique on public.ampro_sync_requests(ampro_team, cycle_id)
  where status in ('pending','processing');
create index if not exists ampro_sync_queue_idx on public.ampro_sync_requests(status, requested_at);
alter table public.ampro_sync_requests enable row level security;
revoke all on public.ampro_sync_requests from public, anon, authenticated;
grant all on public.ampro_sync_requests to service_role;
grant select(id,equipe_id,ampro_team,cycle_id,status,requested_at,finished_at,error_code) on public.ampro_sync_requests to authenticated;
drop policy if exists ampro_sync_read on public.ampro_sync_requests;
create policy ampro_sync_read on public.ampro_sync_requests for select to authenticated using (private.eh_membro(equipe_id));

create or replace function public.ampro_request_refresh(p_cycle text)
returns table(id uuid, ampro_team text, cycle_id text, status text)
language plpgsql security definer set search_path = '' as $$
declare actor uuid := auth.uid(); target record; item public.ampro_sync_requests; count_allowed integer := 0;
begin
  if actor is null or not exists(select 1 from public.perfis p where p.id = actor and p.ativo) then
    raise exception 'Sessão inválida' using errcode = '42501';
  end if;
  if p_cycle is null or p_cycle !~ '^\d{4}-(0[1-9]|1[0-2])$' then raise exception 'Ciclo inválido' using errcode = '22023'; end if;
  -- Serializa coalescência e limite; atualizar várias abas não multiplica a fila.
  perform pg_catalog.pg_advisory_xact_lock(617362, 746179);
  if (select count(*) from public.ampro_sync_requests q where q.requested_by = actor and q.requested_at > now() - interval '1 minute') >= 10 then
    raise exception 'Aguarde antes de solicitar novamente' using errcode = '54000';
  end if;
  for target in select a.ampro_id, a.equipe_id from public.ampro_equipes a where private.eh_membro(a.equipe_id) order by a.ampro_id loop
    count_allowed := count_allowed + 1;
    select q.* into item from public.ampro_sync_requests q
      where q.ampro_team = target.ampro_id and q.cycle_id = p_cycle
        and q.status in ('pending','processing')
      order by q.requested_at desc limit 1;
    if not found then
      insert into public.ampro_sync_requests(equipe_id, ampro_team, cycle_id, requested_by)
        values(target.equipe_id, target.ampro_id, p_cycle, actor) returning * into item;
    end if;
    id := item.id; ampro_team := item.ampro_team; cycle_id := item.cycle_id; status := item.status;
    return next;
  end loop;
  if count_allowed = 0 then raise exception 'Equipe não autorizada' using errcode = '42501'; end if;
end $$;
revoke all on function public.ampro_request_refresh(text) from public, anon;
grant execute on function public.ampro_request_refresh(text) to authenticated;

create or replace function public.ampro_claim_refresh(p_key uuid)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare allowed text[]; item public.ampro_sync_requests;
begin
  select k.equipes into allowed from public.ampro_chaves k where k.id = p_key and k.ativa;
  if allowed is null then raise exception 'Chave inválida' using errcode = '42501'; end if;
  update public.ampro_sync_requests q set status = 'failed', finished_at = now(), error_code = 'worker_unavailable', lease_id = null, leased_by = null, lease_until = null
    where q.ampro_team = any(allowed) and q.status = 'processing' and q.lease_until <= now() and q.attempts >= 3;
  select q.* into item from public.ampro_sync_requests q
    where q.ampro_team = any(allowed) and q.attempts < 3
      and (q.status = 'pending' or (q.status = 'processing' and q.lease_until <= now()))
    order by q.requested_at, q.id for update skip locked limit 1;
  if not found then return jsonb_build_object('schemaVersion',1,'requests','[]'::jsonb); end if;
  update public.ampro_sync_requests q set status = 'processing', attempts = q.attempts + 1,
    lease_id = gen_random_uuid(), leased_by = p_key, lease_until = now() + interval '5 minutes', error_code = null
    where q.id = item.id returning * into item;
  return jsonb_build_object('schemaVersion',1,'requests',jsonb_build_array(jsonb_build_object(
    'id',item.id,'leaseId',item.lease_id,'teamId',item.ampro_team,'competence',item.cycle_id)));
end $$;
revoke all on function public.ampro_claim_refresh(uuid) from public, anon, authenticated;
grant execute on function public.ampro_claim_refresh(uuid) to service_role;

create or replace function public.ampro_finish_refresh(p_key uuid, p_id uuid, p_lease uuid, p_ok boolean, p_revision text default null, p_error text default null)
returns jsonb language plpgsql security definer set search_path = '' as $$
declare item public.ampro_sync_requests;
begin
  select q.* into item from public.ampro_sync_requests q where q.id = p_id and q.status = 'processing'
    and q.leased_by = p_key and q.lease_id = p_lease and q.lease_until > now()
    and exists(select 1 from public.ampro_chaves k where k.id = p_key and k.ativa and q.ampro_team = any(k.equipes)) for update;
  if not found then raise exception 'Reserva inválida ou expirada' using errcode = '42501'; end if;
  if p_ok is null then raise exception 'Resultado inválido' using errcode = '22023'; end if;
  if p_ok and (p_revision is null or p_revision !~ '^[a-f0-9]{64}$' or not exists(
    select 1 from public.ampro_recibos r where r.equipe_id = item.equipe_id and r.competencia = item.cycle_id and r.revisao = p_revision
  )) then raise exception 'Espelho ainda não confirmado no banco' using errcode = '22023'; end if;
  if not p_ok and (p_error is null or p_error not in ('source_unavailable','sync_failed')) then raise exception 'Erro inválido' using errcode = '22023'; end if;
  update public.ampro_sync_requests q set status = case when p_ok then 'done' else 'failed' end,
    finished_at = now(), error_code = case when p_ok then null else p_error end, lease_id = null, leased_by = null, lease_until = null where q.id = item.id;
  return jsonb_build_object('accepted',true,'id',item.id,'status',case when p_ok then 'done' else 'failed' end);
end $$;
revoke all on function public.ampro_finish_refresh(uuid,uuid,uuid,boolean,text,text) from public, anon, authenticated;
grant execute on function public.ampro_finish_refresh(uuid,uuid,uuid,boolean,text,text) to service_role;


-- =============================================================================
-- 17. Tarefas: "Empresa" (cliente) separada do "Requerente" (quem pediu, texto livre)
--     Até aqui a coluna requerente guardava a empresa. Na primeira execução, copia
--     esse valor para empresa e limpa requerente. Pode rodar de novo sem efeito.
-- =============================================================================
do $$
begin
  if not exists (select 1 from information_schema.columns
                 where table_schema = 'public' and table_name = 'tarefas' and column_name = 'empresa') then
    alter table public.tarefas add column empresa text not null default 'Interno';
    update public.tarefas set empresa = coalesce(nullif(btrim(requerente), ''), 'Interno');
    update public.tarefas set requerente = '';
  end if;
end $$;
alter table public.tarefas alter column requerente drop not null;
alter table public.tarefas alter column requerente set default '';


-- =============================================================================
-- 18. Calendário oficial: a decisão (aprovar/rejeitar) vira regra e vale para os meses seguintes
--     Chave da regra = órgão + título da obrigação (ex.: 'RFB|irrf — darf'). Quando a rotina diária
--     cria um rascunho novo dessa obrigação, ele já nasce aprovado (ou rejeitado), sem nova revisão.
--     "Desfazer" no Administração remove a regra e o rascunho volta a precisar de revisão.
-- =============================================================================
create table if not exists public.obrigacoes_regras (
  chave       text primary key,
  orgao       text not null,
  titulo      text not null,
  decisao     text not null check (decisao in ('aprovado','rejeitado')),
  decidido_por uuid references public.perfis (id) on delete set null,
  decidido_em timestamptz not null default now()
);
alter table public.obrigacoes_regras enable row level security;
drop policy if exists obrigacoes_regras_select on public.obrigacoes_regras;
create policy obrigacoes_regras_select on public.obrigacoes_regras for select to authenticated
  using (private.tem_papel_em_alguma_equipe(array['gestor_fiscal']));
revoke all on public.obrigacoes_regras from public, anon, authenticated;
grant select on public.obrigacoes_regras to authenticated;
grant all on public.obrigacoes_regras to service_role;

create or replace function private.obr_chave(p_orgao text, p_titulo text)
returns text language sql immutable set search_path = '' as $$
  select btrim(p_orgao) || '|' || lower(regexp_replace(btrim(p_titulo), '\s+', ' ', 'g'))
$$;

-- Rascunho novo que casa com uma regra já nasce decidido.
create or replace function private.obr_aplicar_regra()
returns trigger language plpgsql security definer set search_path = '' as $$
declare r public.obrigacoes_regras;
begin
  if new.status <> 'rascunho' then return new; end if;
  select * into r from public.obrigacoes_regras where chave = private.obr_chave(new.orgao, new.titulo);
  if not found then return new; end if;
  new.status := r.decisao;
  if r.decisao = 'aprovado' then
    new.aprovado_por := r.decidido_por; new.aprovado_em := now();
    -- nova versão aprovada substitui a anterior
    if new.substitui_id is not null then
      update public.obrigacoes_oficiais set status = 'substituido' where id = new.substitui_id and status = 'aprovado';
    end if;
  end if;
  return new;
end $$;
drop trigger if exists obrigacoes_aplicar_regra on public.obrigacoes_oficiais;
create trigger obrigacoes_aplicar_regra before insert on public.obrigacoes_oficiais
  for each row execute function private.obr_aplicar_regra();

-- Chamada pela tela depois de aprovar/rejeitar/desfazer: grava a regra e replica nos rascunhos dos meses seguintes.
-- p_decisao: 'aprovado' | 'rejeitado' | 'rascunho' (= desfazer: apaga a regra).
create or replace function public.obrigacoes_gravar_regras(p_ids uuid[], p_decisao text)
returns integer language plpgsql security definer set search_path = '' as $$
declare k record; replicadas integer := 0; n integer; prox date := (date_trunc('month', current_date) + interval '1 month')::date;
begin
  if not private.tem_papel_em_alguma_equipe(array['gestor_fiscal']) then
    raise exception 'Só o gestor fiscal altera o calendário oficial' using errcode = '42501';
  end if;
  if p_decisao not in ('aprovado','rejeitado','rascunho') then raise exception 'Decisão inválida' using errcode = '22023'; end if;
  for k in select distinct o.orgao, o.titulo from public.obrigacoes_oficiais o where o.id = any(p_ids) loop
    if p_decisao = 'rascunho' then
      delete from public.obrigacoes_regras where chave = private.obr_chave(k.orgao, k.titulo);
      continue;
    end if;
    insert into public.obrigacoes_regras (chave, orgao, titulo, decisao, decidido_por)
      values (private.obr_chave(k.orgao, k.titulo), k.orgao, k.titulo, p_decisao, auth.uid())
      on conflict (chave) do update set decisao = excluded.decisao, decidido_por = excluded.decidido_por, decidido_em = now();
    update public.obrigacoes_oficiais o
       set status = p_decisao,
           aprovado_por = case when p_decisao = 'aprovado' then auth.uid() end,
           aprovado_em = case when p_decisao = 'aprovado' then now() end
     where o.status = 'rascunho' and o.vencimento >= prox
       and private.obr_chave(o.orgao, o.titulo) = private.obr_chave(k.orgao, k.titulo);
    get diagnostics n = row_count; replicadas := replicadas + n;
  end loop;
  return replicadas;
end $$;
revoke all on function public.obrigacoes_gravar_regras(uuid[], text) from public, anon;
grant execute on function public.obrigacoes_gravar_regras(uuid[], text) to authenticated;

-- Regras iniciais a partir do que já foi decidido (aprovadas; rejeitadas só se a obrigação nunca foi aprovada).
insert into public.obrigacoes_regras (chave, orgao, titulo, decisao, decidido_por, decidido_em)
select distinct on (private.obr_chave(o.orgao, o.titulo)) private.obr_chave(o.orgao, o.titulo), o.orgao, o.titulo, 'aprovado', o.aprovado_por, coalesce(o.aprovado_em, now())
  from public.obrigacoes_oficiais o where o.status = 'aprovado'
 order by private.obr_chave(o.orgao, o.titulo), o.aprovado_em desc nulls last
on conflict (chave) do nothing;
insert into public.obrigacoes_regras (chave, orgao, titulo, decisao)
select distinct on (private.obr_chave(o.orgao, o.titulo)) private.obr_chave(o.orgao, o.titulo), o.orgao, o.titulo, 'rejeitado'
  from public.obrigacoes_oficiais o where o.status = 'rejeitado'
   and not exists (select 1 from public.obrigacoes_oficiais a where a.status = 'aprovado' and private.obr_chave(a.orgao, a.titulo) = private.obr_chave(o.orgao, o.titulo))
on conflict (chave) do nothing;


-- =============================================================================
-- 19. Placar mensal de entregas por usuário (POST /deliveries do AM PRO)
-- =============================================================================
-- Executar no Tax Manager antes de publicar deliveries.ts (rota POST /deliveries).
-- Placar mensal de entregas por usuário enviado pelo AM PRO: no prazo / atividades do mês.
-- Gravação somente pelo receptor (service_role); leitura pelos membros da equipe.

create table if not exists public.ampro_entregas_resumo (
  equipe_id uuid not null references public.equipes(id) on delete cascade,
  competencia text not null check (competencia ~ '^\d{4}-(0[1-9]|1[0-2])$'),
  ampro_equipe text not null,
  revisao text not null,
  origem_em timestamptz not null,
  atividades integer not null, entregues integer not null, no_prazo integer not null,
  atrasadas integer not null, sem_data integer not null, abertas integer not null,
  placar text not null,
  recebido_em timestamptz not null default now(),
  primary key (equipe_id, competencia)
);

create table if not exists public.ampro_entregas_usuarios (
  equipe_id uuid not null,
  competencia text not null,
  usuario_chave text not null,
  ampro_usuario text,
  nome text not null,
  atividades integer not null, entregues integer not null, no_prazo integer not null,
  atrasadas integer not null, sem_data integer not null, abertas integer not null,
  placar text not null,
  primary key (equipe_id, competencia, usuario_chave),
  foreign key (equipe_id, competencia) references public.ampro_entregas_resumo(equipe_id, competencia) on delete cascade
);

alter table public.ampro_entregas_resumo enable row level security;
alter table public.ampro_entregas_usuarios enable row level security;
revoke all on public.ampro_entregas_resumo, public.ampro_entregas_usuarios from public, anon, authenticated;
grant all on public.ampro_entregas_resumo, public.ampro_entregas_usuarios to service_role;
grant select on public.ampro_entregas_resumo, public.ampro_entregas_usuarios to authenticated;
drop policy if exists ampro_entregas_resumo_read on public.ampro_entregas_resumo;
create policy ampro_entregas_resumo_read on public.ampro_entregas_resumo for select to authenticated using (private.eh_membro(equipe_id));
drop policy if exists ampro_entregas_usuarios_read on public.ampro_entregas_usuarios;
create policy ampro_entregas_usuarios_read on public.ampro_entregas_usuarios for select to authenticated using (private.eh_membro(equipe_id));

-- Substitui o placar da equipe/competência numa transação.
-- Retorna 'accepted', 'duplicate' (mesma revisão repetida) ou 'stale' (origem mais antiga que a gravada).
create or replace function public.ampro_gravar_entregas(
  p_equipe_id uuid, p_ampro_equipe text, p_competencia text, p_revisao text,
  p_origem_em timestamptz, p_totais jsonb, p_usuarios jsonb
) returns text
language plpgsql security definer set search_path = '' as $$
declare atual public.ampro_entregas_resumo;
begin
  -- Serializa envios da mesma equipe/competência.
  perform pg_advisory_xact_lock(hashtext('ampro_entregas:' || p_equipe_id::text || ':' || p_competencia));
  select * into atual from public.ampro_entregas_resumo where equipe_id = p_equipe_id and competencia = p_competencia;
  if found then
    if atual.revisao = p_revisao then return 'duplicate'; end if;
    if atual.origem_em > p_origem_em then return 'stale'; end if;
    delete from public.ampro_entregas_usuarios where equipe_id = p_equipe_id and competencia = p_competencia;
  end if;
  insert into public.ampro_entregas_resumo as r
    (equipe_id, competencia, ampro_equipe, revisao, origem_em, atividades, entregues, no_prazo, atrasadas, sem_data, abertas, placar, recebido_em)
  values (p_equipe_id, p_competencia, p_ampro_equipe, p_revisao, p_origem_em,
    (p_totais->>'activities')::int, (p_totais->>'delivered')::int, (p_totais->>'onTime')::int,
    (p_totais->>'late')::int, (p_totais->>'undated')::int, (p_totais->>'open')::int, p_totais->>'score', now())
  on conflict (equipe_id, competencia) do update set
    ampro_equipe = excluded.ampro_equipe, revisao = excluded.revisao, origem_em = excluded.origem_em,
    atividades = excluded.atividades, entregues = excluded.entregues, no_prazo = excluded.no_prazo,
    atrasadas = excluded.atrasadas, sem_data = excluded.sem_data, abertas = excluded.abertas,
    placar = excluded.placar, recebido_em = now();
  insert into public.ampro_entregas_usuarios
    (equipe_id, competencia, usuario_chave, ampro_usuario, nome, atividades, entregues, no_prazo, atrasadas, sem_data, abertas, placar)
  select p_equipe_id, p_competencia, u->>'key', nullif(u->>'userId', ''), u->>'name',
    (u->>'activities')::int, (u->>'delivered')::int, (u->>'onTime')::int,
    (u->>'late')::int, (u->>'undated')::int, (u->>'open')::int, u->>'score'
  from jsonb_array_elements(p_usuarios) as u;
  return 'accepted';
end $$;
revoke all on function public.ampro_gravar_entregas(uuid, text, text, text, timestamptz, jsonb, jsonb) from public, anon, authenticated;
grant execute on function public.ampro_gravar_entregas(uuid, text, text, text, timestamptz, jsonb, jsonb) to service_role;


-- =============================================================================
-- 20. Histórico de alterações de status nas tarefas + Check List padrão das validações
--     * tarefas.historico: lista de {status, em, por, motivo} (do mais antigo ao mais recente)
--     * dados_equipe aceita a coleção 'checklist' (um documento por equipe, id = 'unico')
--     Pode rodar de novo sem efeito.
-- =============================================================================
alter table public.tarefas add column if not exists historico jsonb not null default '[]'::jsonb;
alter table public.tarefas drop constraint if exists tarefas_historico_array;
alter table public.tarefas add constraint tarefas_historico_array check (jsonb_typeof(historico) = 'array');

alter table public.dados_equipe drop constraint if exists dados_equipe_colecao_check;
alter table public.dados_equipe add constraint dados_equipe_colecao_check
  check (colecao in ('validacoes','arquivos','mapeamento','projetos','categorias','eventos','checklist'));


-- =============================================================================
-- 21. Feriados oficiais (federal, estadual e municipal): mesma lógica do calendário oficial (seção 18)
--     * A rotina diária (scripts/ingestao-feriados.mjs) busca os feriados e pontos facultativos e grava
--       cada um como RASCUNHO. Nada aparece para os usuários sem a aprovação do gestor fiscal.
--     * Mudou a descrição na fonte = nova versão (a anterior fica 'substituido' quando a nova é aprovada).
--       Mudou a data = rascunho novo na data nova; o gestor decide o antigo na revisão.
--     * A decisão vira regra por feriado (esfera + UF + município + tipo + nome): os anos seguintes já
--       chegam decididos. "Desfazer" apaga a regra.
--     * feriados_locais diz quais municípios (e estados) a rotina busca. Os estados das empresas do AM PRO
--       entram sozinhos; município precisa estar aqui (o espelho do AM PRO não traz município).
--     Pode rodar de novo sem efeito.
-- =============================================================================
create table if not exists public.feriados_locais (
  id           uuid primary key default gen_random_uuid(),
  uf           char(2) not null check (uf ~ '^[A-Z]{2}$'),
  municipio    text not null default '',                 -- '' = só o estado
  codigo_ibge  text not null default '',                 -- '' = a rotina acha pelo nome
  criado_por   uuid references public.perfis (id) on delete set null default auth.uid(),
  criado_em    timestamptz not null default now(),
  unique (uf, municipio)
);
insert into public.feriados_locais (uf, municipio, codigo_ibge, criado_por)
values ('AM', 'Manaus', '1302603', null)
on conflict (uf, municipio) do nothing;

create table if not exists public.feriados_oficiais (
  id            uuid primary key default gen_random_uuid(),
  nome          text not null,
  tipo          text not null check (tipo in ('feriado','ponto_facultativo')),
  esfera        text not null check (esfera in ('federal','estadual','municipal')),
  uf            text not null default '',                -- '' = nacional
  municipio     text not null default '',                -- '' = todo o estado (ou nacional)
  codigo_ibge   text not null default '',
  data          date not null,
  descricao     text,
  fonte         text not null,
  fonte_url     text,
  versao        integer not null default 1,
  status        text not null default 'rascunho'
                  check (status in ('rascunho','aprovado','substituido','rejeitado')),
  substitui_id  uuid references public.feriados_oficiais (id) on delete set null,
  ingestao_id   uuid references public.obrigacoes_ingestoes (id) on delete set null,
  aprovado_por  uuid references public.perfis (id) on delete set null,
  aprovado_em   timestamptz,
  criado_em     timestamptz not null default now(),
  check ((esfera = 'federal') = (uf = '')),
  check ((esfera = 'municipal') = (codigo_ibge <> '')),
  unique (esfera, uf, codigo_ibge, tipo, nome, data, versao)
);
create index if not exists feriados_status_data_idx on public.feriados_oficiais (status, data);
create index if not exists feriados_local_idx on public.feriados_oficiais (uf, codigo_ibge, data);

create table if not exists public.feriados_regras (
  chave        text primary key,
  decisao      text not null check (decisao in ('aprovado','rejeitado')),
  decidido_por uuid references public.perfis (id) on delete set null,
  decidido_em  timestamptz not null default now()
);

create or replace function private.feriado_chave(p_esfera text, p_uf text, p_ibge text, p_tipo text, p_nome text)
returns text language sql immutable set search_path = '' as $$
  select p_esfera || '|' || coalesce(p_uf, '') || '|' || coalesce(p_ibge, '') || '|' || p_tipo || '|'
         || lower(regexp_replace(btrim(p_nome), '\s+', ' ', 'g'))
$$;

-- Rascunho novo que casa com uma regra já nasce decidido.
create or replace function private.feriado_aplicar_regra()
returns trigger language plpgsql security definer set search_path = '' as $$
declare r public.feriados_regras;
begin
  if new.status <> 'rascunho' then return new; end if;
  select * into r from public.feriados_regras
   where chave = private.feriado_chave(new.esfera, new.uf, new.codigo_ibge, new.tipo, new.nome);
  if not found then return new; end if;
  new.status := r.decisao;
  if r.decisao = 'aprovado' then
    new.aprovado_por := r.decidido_por; new.aprovado_em := now();
    if new.substitui_id is not null then
      update public.feriados_oficiais set status = 'substituido' where id = new.substitui_id and status = 'aprovado';
    end if;
  end if;
  return new;
end $$;
drop trigger if exists feriados_aplicar_regra on public.feriados_oficiais;
create trigger feriados_aplicar_regra before insert on public.feriados_oficiais
  for each row execute function private.feriado_aplicar_regra();

-- Chamada pela tela depois de aprovar/rejeitar/desfazer: grava a regra e decide os rascunhos dos meses seguintes.
-- p_decisao: 'aprovado' | 'rejeitado' | 'rascunho' (= desfazer: apaga a regra).
create or replace function public.feriados_gravar_regras(p_ids uuid[], p_decisao text)
returns integer language plpgsql security definer set search_path = '' as $$
declare k record; ch text; replicadas integer := 0; n integer; prox date := (date_trunc('month', current_date) + interval '1 month')::date;
begin
  if not private.tem_papel_em_alguma_equipe(array['gestor_fiscal']) then
    raise exception 'Só o gestor fiscal altera os feriados oficiais' using errcode = '42501';
  end if;
  if p_decisao not in ('aprovado','rejeitado','rascunho') then raise exception 'Decisão inválida' using errcode = '22023'; end if;
  for k in select distinct f.esfera, f.uf, f.codigo_ibge, f.tipo, f.nome from public.feriados_oficiais f where f.id = any(p_ids) loop
    ch := private.feriado_chave(k.esfera, k.uf, k.codigo_ibge, k.tipo, k.nome);
    if p_decisao = 'rascunho' then
      delete from public.feriados_regras where chave = ch;
      continue;
    end if;
    insert into public.feriados_regras (chave, decisao, decidido_por) values (ch, p_decisao, auth.uid())
      on conflict (chave) do update set decisao = excluded.decisao, decidido_por = excluded.decidido_por, decidido_em = now();
    update public.feriados_oficiais f
       set status = p_decisao,
           aprovado_por = case when p_decisao = 'aprovado' then auth.uid() end,
           aprovado_em = case when p_decisao = 'aprovado' then now() end
     where f.status = 'rascunho' and f.data >= prox
       and private.feriado_chave(f.esfera, f.uf, f.codigo_ibge, f.tipo, f.nome) = ch;
    get diagnostics n = row_count; replicadas := replicadas + n;
  end loop;
  return replicadas;
end $$;
revoke all on function public.feriados_gravar_regras(uuid[], text) from public, anon;
grant execute on function public.feriados_gravar_regras(uuid[], text) to authenticated;

-- RLS: aprovados para todos os logados; rascunhos, rejeitados, regras e locais só para o gestor fiscal.
alter table public.feriados_oficiais enable row level security;
drop policy if exists feriados_select on public.feriados_oficiais;
drop policy if exists feriados_update on public.feriados_oficiais;
create policy feriados_select on public.feriados_oficiais for select to authenticated
  using (status = 'aprovado' or private.tem_papel_em_alguma_equipe(array['gestor_fiscal']));
create policy feriados_update on public.feriados_oficiais for update to authenticated
  using (private.tem_papel_em_alguma_equipe(array['gestor_fiscal']))
  with check (private.tem_papel_em_alguma_equipe(array['gestor_fiscal']));
revoke insert, update, delete on public.feriados_oficiais from authenticated;
grant  select on public.feriados_oficiais to authenticated;
grant  update (status, aprovado_por, aprovado_em) on public.feriados_oficiais to authenticated;
grant  all on public.feriados_oficiais to service_role;

alter table public.feriados_regras enable row level security;
drop policy if exists feriados_regras_select on public.feriados_regras;
create policy feriados_regras_select on public.feriados_regras for select to authenticated
  using (private.tem_papel_em_alguma_equipe(array['gestor_fiscal']));
revoke all on public.feriados_regras from public, anon, authenticated;
grant select on public.feriados_regras to authenticated;
grant all on public.feriados_regras to service_role;

alter table public.feriados_locais enable row level security;
drop policy if exists feriados_locais_select on public.feriados_locais;
drop policy if exists feriados_locais_insert on public.feriados_locais;
drop policy if exists feriados_locais_delete on public.feriados_locais;
create policy feriados_locais_select on public.feriados_locais for select to authenticated using (true);
create policy feriados_locais_insert on public.feriados_locais for insert to authenticated
  with check (private.tem_papel_em_alguma_equipe(array['gestor_fiscal']));
create policy feriados_locais_delete on public.feriados_locais for delete to authenticated
  using (private.tem_papel_em_alguma_equipe(array['gestor_fiscal']));
revoke update on public.feriados_locais from authenticated;
grant select, insert, delete on public.feriados_locais to authenticated;
grant all on public.feriados_locais to service_role;

drop trigger if exists auditoria on public.feriados_oficiais;
create trigger auditoria after insert or update or delete on public.feriados_oficiais
  for each row execute function private.registrar_auditoria();
