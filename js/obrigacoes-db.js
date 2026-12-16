// Calendário oficial no banco (tabela public.obrigacoes_oficiais).
// Leitura: qualquer usuário logado vê as APROVADAS; o gestor fiscal vê também rascunhos e rejeitadas (RLS).
// Escrita: só o gestor fiscal, e só nas colunas status/aprovado_por/aprovado_em (GRANT de coluna).
// Quem grava os rascunhos é a rotina diária (scripts/ingestao-*.mjs).

import { supabase } from './supabase-client.js';
import { salvarEventosOficiais } from './dados-teste.js';
import { feriadosAprovados, localDoFeriado } from './feriados-db.js';

const COLUNAS = 'id,titulo,orgao,esfera,uf,vencimento,descricao,fonte_url,versao,status,substitui_id';
const TAM = 1000; // limite de linhas por consulta do PostgREST

async function paginar(montar) {
  const out = [];
  for (let de = 0; ; de += TAM) {
    const { data, error } = await montar().range(de, de + TAM - 1);
    if (error) throw error;
    out.push(...data);
    if (data.length < TAM) break;
  }
  return out;
}

const p2 = (n) => String(n).padStart(2, '0');
export function intervaloDoMes(ym) { // 'AAAA-MM' -> [primeiro dia, primeiro dia do mês seguinte)
  const [a, m] = ym.split('-').map(Number);
  const prox = m === 12 ? `${a + 1}-01-01` : `${a}-${p2(m + 1)}-01`;
  return [`${a}-${p2(m)}-01`, prox];
}

/** Lista para a tela de revisão. status '' = todos; ym 'AAAA-MM' = só esse mês ('' = todos os meses). */
export async function listarObrigacoes({ status = '', ym = '' } = {}) {
  return paginar(() => {
    let q = supabase.from('obrigacoes_oficiais').select(COLUNAS).order('vencimento').order('titulo');
    if (status) q = q.eq('status', status);
    if (ym) { const [de, ate] = intervaloDoMes(ym); q = q.gte('vencimento', de).lt('vencimento', ate); }
    return q;
  });
}

/** Contagem por situação (para os números da tela). */
export async function contarPorStatus(ym = '') {
  const out = {};
  for (const st of ['rascunho', 'aprovado', 'rejeitado']) {
    let q = supabase.from('obrigacoes_oficiais').select('id', { count: 'exact', head: true }).eq('status', st);
    if (ym) { const [de, ate] = intervaloDoMes(ym); q = q.gte('vencimento', de).lt('vencimento', ate); }
    const { count, error } = await q;
    if (error) throw error;
    out[st] = count ?? 0;
  }
  return out;
}

/**
 * Muda a situação de várias obrigações. Retorna quantas foram realmente alteradas
 * (a RLS não dá erro quando o usuário não tem permissão: simplesmente não altera nada).
 * Aprovar uma nova versão marca a anterior como 'substituido'.
 * Depois de alterar, grava a decisão como regra da obrigação (órgão + título): os rascunhos dos meses seguintes
 * e os que a rotina diária criar depois já nascem com a mesma decisão. 'rascunho' (Desfazer) apaga a regra.
 * Retorna { alteradas, replicadas } (replicadas = rascunhos futuros que a regra já decidiu agora).
 */
export async function mudarStatus(lista, status) {
  const { data: { session } } = await supabase.auth.getSession();
  if (!session) throw new Error('Sessão expirada. Entre de novo.');
  const campos = status === 'aprovado'
    ? { status, aprovado_por: session.user.id, aprovado_em: new Date().toISOString() }
    : { status, aprovado_por: null, aprovado_em: null };
  const ids = lista.map(o => o.id);
  let alteradas = 0;
  for (let i = 0; i < ids.length; i += 100) {
    const { data, error } = await supabase.from('obrigacoes_oficiais').update(campos).in('id', ids.slice(i, i + 100)).select('id');
    if (error) throw error;
    alteradas += data.length;
  }
  if (status === 'aprovado') {
    const antigas = [...new Set(lista.map(o => o.substitui_id).filter(Boolean))];
    for (let i = 0; i < antigas.length; i += 100) {
      const { error } = await supabase.from('obrigacoes_oficiais').update({ status: 'substituido' })
        .in('id', antigas.slice(i, i + 100)).eq('status', 'aprovado');
      if (error) throw error;
    }
  }
  let replicadas = 0, regraErro = '';
  if (alteradas) {
    // a regra só vale para o que realmente mudou (a RLS não avisa quando nega); falha aqui não desfaz a decisão já gravada
    const { data, error } = await supabase.rpc('obrigacoes_gravar_regras', { p_ids: ids, p_decisao: status });
    if (error) regraErro = error.message || 'falha ao gravar a regra'; else replicadas = Number(data) || 0;
  }
  await atualizarOficiais().catch(() => {});
  return { alteradas, replicadas, regraErro };
}

/** Busca as aprovadas e os feriados aprovados (ano anterior em diante) e guarda no cache local usado pelo Calendário e pelos relatórios. */
export async function atualizarOficiais() {
  const desde = `${new Date().getFullYear() - 1}-01-01`;
  const linhas = await paginar(() => supabase.from('obrigacoes_oficiais')
    .select('titulo,orgao,vencimento,descricao,fonte_url').eq('status', 'aprovado').gte('vencimento', desde).order('vencimento'));
  const eventos = {};
  linhas.forEach(o => {
    (eventos[o.vencimento] = eventos[o.vencimento] || []).push({ title: `${o.orgao} — ${o.titulo}`, type: 'oficial', descricao: o.descricao, fonte: o.fonte_url });
  });
  // Feriados aprovados entram no mesmo cache. Se a leitura falhar, as obrigações seguem sendo gravadas.
  const feriados = await feriadosAprovados(desde).catch(() => []);
  feriados.forEach(f => {
    const rotulo = f.tipo === 'ponto_facultativo' ? 'Ponto facultativo' : 'Feriado';
    (eventos[f.data] = eventos[f.data] || []).push({ title: `${rotulo} — ${f.nome} (${localDoFeriado(f)})`, type: 'oficial', descricao: f.descricao, fonte: f.fonte_url });
  });
  salvarEventosOficiais(eventos);
  return eventos;
}
