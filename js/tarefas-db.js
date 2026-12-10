// Tarefas no banco (tabela public.tarefas).
// Cada analista trabalha na sua equipe: a equipe vem de membros_equipe e a RLS do banco
// garante que ninguém lê ou grava tarefas de outra equipe.
// A tela usa o formato "tarefa/delegadoPara/notificar"; aqui ele é convertido de/para o banco.
// Uma cópia vai para o armazenamento local só para Painel e Relatórios lerem o mesmo formato.

import { gravar, isoDe } from './dados-teste.js';
import { unirMembros, acharMembro } from './membros.js';

export const SEM_DELEGADO = 'Sem delegado';
const COLUNAS = 'id,equipe_id,titulo,tipo,prioridade,status,empresa,requerente,responsavel_id,delegado_nome,prazo,observacoes,notificar_email,concluida_em,criado_em,historico';
const TAM = 1000;

let memo = null; // { usuarioId, ctx } — a equipe não muda durante a sessão

/**
 * Equipe do usuário logado e as pessoas dela. `membros` = quem aparece em "Delegado para" e "Membro em validação":
 * os usuários da equipe no AM PRO + os analistas com login no Tax Manager (id/email só para estes).
 * null se o usuário não pertence a nenhuma equipe.
 *
 * Gestor geral (gestor_fiscal em mais de uma equipe e analista em nenhuma): `gestorGeral = true` e `equipes`
 * traz todas as equipes que ele gere, cada uma com o analista e as pessoas dela. As Tarefas leem e gravam em
 * todas elas (a RLS já permite). `equipeId` continua sendo uma equipe só, para as telas que ainda trabalham
 * com uma equipe por vez (Validações, Conhecimento, Projetos).
 */
export async function contextoEquipe(supabase) {
  const { data: { session } } = await supabase.auth.getSession();
  if (!session) return null;
  const eu = session.user.id;
  if (memo && memo.usuarioId === eu) return memo.ctx;
  const { data: meus, error } = await supabase.from('membros_equipe')
    .select('equipe_id,papel,equipes(nome)').eq('usuario_id', eu).eq('ativo', true);
  if (error) throw error;
  if (!meus?.length) return null;
  const nomeEquipe = new Map(meus.map(m => [m.equipe_id, m.equipes?.nome || '']));
  const geridas = [...new Set(meus.filter(m => m.papel === 'gestor_fiscal').map(m => m.equipe_id))];
  const gestorGeral = !meus.some(m => m.papel === 'analista') && geridas.length > 1;
  const alvo = meus.find(m => m.papel === 'analista') || meus[0];
  const ids = gestorGeral
    ? geridas.sort((x, y) => nomeEquipe.get(x).localeCompare(nomeEquipe.get(y), 'pt-BR'))
    : [alvo.equipe_id];

  const { data: colegas, error: e2 } = await supabase.from('membros_equipe')
    .select('equipe_id,usuario_id').in('equipe_id', ids).eq('papel', 'analista').eq('ativo', true);
  if (e2) throw e2;
  const idsPessoas = [...new Set((colegas || []).map(c => c.usuario_id))];
  let perfis = [];
  if (idsPessoas.length) {
    const { data, error: e3 } = await supabase.from('perfis').select('id,nome,email').in('id', idsPessoas);
    if (e3) throw e3;
    perfis = (data || []).map(p => ({ id: p.id, email: p.email, nome: (p.nome || '').trim() || p.email.split('@')[0] }));
  }
  // pessoas do AM PRO (se a função ainda não existir no banco, segue só com os analistas)
  let doAmPro = [];
  try {
    const { data, error: e4 } = await supabase.rpc('ampro_membros');
    if (e4) throw e4;
    doAmPro = data || [];
  } catch (e) { console.warn('Membros do AM PRO indisponíveis:', e?.message || e); }

  const equipes = ids.map(id => {
    const analistas = perfis.filter(p => (colegas || []).some(c => c.equipe_id === id && c.usuario_id === p.id));
    const am = doAmPro.filter(l => l.equipe_id === id).map(l => ({ nome: l.nome, usuario: l.usuario || '' }));
    return { id, nome: nomeEquipe.get(id) || '', analistas, membros: unirMembros([...am, ...analistas]) };
  });
  const principal = equipes[0];
  const ctx = {
    usuarioId: eu, equipeId: principal.id, equipeNome: principal.nome, gestorGeral, equipes,
    analistas: perfis, membros: gestorGeral ? unirMembros(equipes.flatMap(e => e.membros)) : principal.membros,
  };
  memo = { usuarioId: eu, ctx };
  return ctx;
}

/** Pessoas (para "Delegado para") de uma equipe do contexto. */
export function membrosDaEquipe(ctx, equipeId) {
  return (ctx.equipes?.find(e => e.id === equipeId) || ctx).membros;
}

/** Nome canônico da pessoa da equipe para o texto digitado, ou SEM_DELEGADO se não houver correspondência. */
export function resolverDelegado(ctx, texto, equipeId = ctx.equipeId) {
  return acharMembro(membrosDaEquipe(ctx, equipeId), texto)?.nome || SEM_DELEGADO;
}

const dia = (ts) => (ts ? isoDe(new Date(ts)) : '');

function paraTela(r, ctx) {
  const resp = ctx.analistas.find(m => m.id === r.responsavel_id);
  const nome = (r.delegado_nome || '').trim() || (resp ? resp.nome : '');
  const equipeId = r.equipe_id || ctx.equipeId;
  return {
    id: r.id, equipeId, tarefa: r.titulo, tipo: r.tipo, prioridade: r.prioridade, status: r.status,
    empresa: r.empresa || 'Interno', requerente: r.requerente || '', delegadoPara: nome ? (acharMembro(membrosDaEquipe(ctx, equipeId), nome)?.nome || nome) : SEM_DELEGADO,
    prazo: r.prazo || '', observacoes: r.observacoes || '', notificar: r.notificar_email || '',
    criadoEm: dia(r.criado_em), concluidaEm: dia(r.concluida_em),
    historico: Array.isArray(r.historico) ? r.historico : [],
  };
}

function paraBanco(t, ctx) {
  const equipeId = t.equipeId || ctx.equipeId;
  const m = t.delegadoPara && t.delegadoPara !== SEM_DELEGADO ? membrosDaEquipe(ctx, equipeId).find(x => x.nome === t.delegadoPara) : null;
  return {
    id: t.id, equipe_id: equipeId, titulo: t.tarefa, tipo: t.tipo, prioridade: t.prioridade, status: t.status,
    empresa: t.empresa || 'Interno', requerente: (t.requerente || '').trim(), responsavel_id: m?.id ?? null, delegado_nome: m ? m.nome : null, prazo: t.prazo || null,
    observacoes: t.observacoes || null, notificar_email: t.notificar || null,
    historico: Array.isArray(t.historico) ? t.historico : [],
  };
}

async function lerTodas(supabase, ctx) {
  const out = [];
  for (let de = 0; ; de += TAM) {
    const { data, error } = await supabase.from('tarefas').select(COLUNAS).in('equipe_id', (ctx.equipes || [{ id: ctx.equipeId }]).map(e => e.id))
      .order('criado_em').range(de, de + TAM - 1);
    if (error) throw error;
    out.push(...data);
    if (data.length < TAM) break;
  }
  return out.map(r => paraTela(r, ctx));
}

/** Lê as tarefas da equipe e atualiza a cópia local usada por Painel e Relatórios. */
export async function sincronizarTarefas(supabase, ctx) {
  const lista = await lerTodas(supabase, ctx);
  gravar('tarefas', lista);
  return lista;
}

/**
 * Mantém as tarefas da tela e o banco iguais. A tela só altera a lista em memória; chamar
 * enviar(lista) compara com o último estado conhecido do banco e grava só o que mudou.
 */
export function criarSincronizador(supabase, ctx, inicial) {
  let base = new Map(inicial.map(t => [t.id, JSON.stringify(paraBanco(t, ctx))]));
  let fila = Promise.resolve();

  async function executar(lista) {
    const atuais = new Map(lista.map(t => [t.id, paraBanco(t, ctx)]));
    const gravar_ = [...atuais].filter(([id, linha]) => base.get(id) !== JSON.stringify(linha)).map(([, l]) => l);
    const apagar = [...base.keys()].filter(id => !atuais.has(id));
    for (let i = 0; i < gravar_.length; i += 200) {
      const { error } = await supabase.from('tarefas').upsert(gravar_.slice(i, i + 200), { onConflict: 'id' });
      if (error) throw error;
    }
    for (let i = 0; i < apagar.length; i += 200) {
      const { error } = await supabase.from('tarefas').delete().in('id', apagar.slice(i, i + 200));
      if (error) throw error;
    }
    base = new Map([...atuais].map(([id, l]) => [id, JSON.stringify(l)]));
  }

  return {
    enviar(lista) {
      const foto = lista.map(t => ({ ...t }));
      fila = fila.catch(() => {}).then(() => executar(foto));
      return fila;
    },
    async recarregar() {
      await fila.catch(() => {});
      const lista = await sincronizarTarefas(supabase, ctx);
      base = new Map(lista.map(t => [t.id, JSON.stringify(paraBanco(t, ctx))]));
      return lista;
    },
  };
}
