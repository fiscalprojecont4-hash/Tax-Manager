// Feriados oficiais no banco (tabela public.feriados_oficiais). Mesma lógica do calendário oficial (obrigacoes-db.js).
// Leitura: qualquer usuário logado vê os APROVADOS; o gestor fiscal vê também rascunhos e rejeitados (RLS).
// Escrita: só o gestor fiscal, e só nas colunas status/aprovado_por/aprovado_em (GRANT de coluna).
// Quem grava os rascunhos é a rotina diária (scripts/ingestao-feriados.mjs).

import { supabase } from './supabase-client.js';

const COLUNAS = 'id,nome,tipo,esfera,uf,municipio,codigo_ibge,data,descricao,fonte_url,versao,status,substitui_id';
const TAM = 1000;
const p2 = (n) => String(n).padStart(2, '0');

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

/** Período do filtro: 'AAAA' (ano todo), 'AAAA-MM' (mês) ou '' (tudo). */
function periodo(q, p) {
  if (/^\d{4}$/.test(p)) return q.gte('data', `${p}-01-01`).lt('data', `${Number(p) + 1}-01-01`);
  if (/^\d{4}-\d{2}$/.test(p)) {
    const [a, m] = p.split('-').map(Number);
    return q.gte('data', `${p}-01`).lt('data', m === 12 ? `${a + 1}-01-01` : `${a}-${p2(m + 1)}-01`);
  }
  return q;
}

/** "Manaus/AM", "AM" ou "Brasil". */
export function localDoFeriado(f) {
  if (f.esfera === 'municipal') return `${f.municipio || f.codigo_ibge}/${f.uf}`;
  if (f.esfera === 'estadual') return f.uf;
  return 'Brasil';
}

export async function listarFeriados({ status = '', periodo: p = '' } = {}) {
  return paginar(() => {
    let q = supabase.from('feriados_oficiais').select(COLUNAS).order('data').order('esfera').order('nome');
    if (status) q = q.eq('status', status);
    return periodo(q, p);
  });
}

export async function contarFeriadosPorStatus(p = '') {
  const out = {};
  for (const st of ['rascunho', 'aprovado', 'rejeitado']) {
    const { count, error } = await periodo(
      supabase.from('feriados_oficiais').select('id', { count: 'exact', head: true }).eq('status', st), p);
    if (error) throw error;
    out[st] = count ?? 0;
  }
  return out;
}

/**
 * Aprova, rejeita ou desfaz (status 'rascunho'). Aprovar uma nova versão marca a anterior como 'substituido'.
 * Depois grava a decisão como regra do feriado (lugar + tipo + nome): os anos seguintes já chegam decididos.
 * Retorna { alteradas, replicadas, regraErro }.
 */
export async function mudarStatusFeriados(lista, status) {
  const { data: { session } } = await supabase.auth.getSession();
  if (!session) throw new Error('Sessão expirada. Entre de novo.');
  const campos = status === 'aprovado'
    ? { status, aprovado_por: session.user.id, aprovado_em: new Date().toISOString() }
    : { status, aprovado_por: null, aprovado_em: null };
  const ids = lista.map(f => f.id);
  let alteradas = 0;
  for (let i = 0; i < ids.length; i += 100) {
    const { data, error } = await supabase.from('feriados_oficiais').update(campos).in('id', ids.slice(i, i + 100)).select('id');
    if (error) throw error;
    alteradas += data.length;
  }
  if (status === 'aprovado') {
    const antigas = [...new Set(lista.map(f => f.substitui_id).filter(Boolean))];
    for (let i = 0; i < antigas.length; i += 100) {
      const { error } = await supabase.from('feriados_oficiais').update({ status: 'substituido' })
        .in('id', antigas.slice(i, i + 100)).eq('status', 'aprovado');
      if (error) throw error;
    }
  }
  let replicadas = 0, regraErro = '';
  if (alteradas) {
    const { data, error } = await supabase.rpc('feriados_gravar_regras', { p_ids: ids, p_decisao: status });
    if (error) regraErro = error.message || 'falha ao gravar a regra'; else replicadas = Number(data) || 0;
  }
  return { alteradas, replicadas, regraErro };
}

/** Feriados aprovados desde uma data, para o cache do Calendário. */
export async function feriadosAprovados(desde) {
  return paginar(() => supabase.from('feriados_oficiais')
    .select('nome,tipo,esfera,uf,municipio,codigo_ibge,data,descricao,fonte_url').eq('status', 'aprovado').gte('data', desde).order('data'));
}

// ---------- lugares buscados pela rotina ----------

export async function listarLocais() {
  const { data, error } = await supabase.from('feriados_locais').select('id,uf,municipio,codigo_ibge').order('uf').order('municipio');
  if (error) throw error;
  return data;
}

/** Inclui um estado (municipio '') ou município. O código IBGE é achado pela rotina, pelo nome. */
export async function incluirLocal(uf, municipio) {
  const { error } = await supabase.from('feriados_locais').insert({ uf, municipio });
  if (error) throw error;
}

export async function removerLocal(id) {
  const { data, error } = await supabase.from('feriados_locais').delete().eq('id', id).select('id');
  if (error) throw error;
  return data.length;
}
