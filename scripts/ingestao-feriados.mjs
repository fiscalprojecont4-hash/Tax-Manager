#!/usr/bin/env node
// Ingestão de feriados (federal, estadual e municipal) -> rascunhos de feriados oficiais.
// Mesma lógica do calendário oficial (ingestao-receita.mjs): tudo entra como RASCUNHO e só aparece
// para os usuários depois da aprovação do gestor fiscal (Administração › Feriados).
//
// Fonte: base pública "feriados-brasil" (github.com/joaopbini/feriados-brasil, licença MIT), um arquivo
// por ano e por tipo: nacional, facultativo (pontos facultativos), estadual (por UF) e municipal (por
// código IBGE). É uma compilação mantida por terceiros, não o Diário Oficial: por isso a revisão do gestor.
//
// Quais lugares buscar: tabela feriados_locais (municípios e estados) + os estados das empresas do AM PRO.
//
// Uso:
//   node scripts/ingestao-feriados.mjs --ano 2026            (grava data/feriados-2026.json, locais = Manaus/AM)
//   node scripts/ingestao-feriados.mjs --ano 2026 --enviar   (lê os locais e grava rascunhos no Supabase)
//
// Para --enviar são necessárias SUPABASE_URL e SUPABASE_SERVICE_KEY (Secret do GitHub, nunca no repositório).
// Mesmo feriado e data com descrição diferente entra como nova versão. Mudança de DATA aparece como rascunho
// novo na data nova (o gestor rejeita o antigo na revisão).

import { writeFile, mkdir } from 'node:fs/promises';
import { fileURLToPath } from 'node:url';

export const BASE = 'https://raw.githubusercontent.com/joaopbini/feriados-brasil/master/dados';
export const LOCAIS_PADRAO = [{ uf: 'AM', municipio: 'Manaus', codigo_ibge: '1302603' }];
const TIPOS = ['nacional', 'facultativo', 'estadual', 'municipal'];

// ---------- parsing (funções puras, testadas com fixtures) ----------

const una = (s) => String(s ?? '').replace(/\s+/g, ' ').trim();
const ibgeDe = (v) => (v === null || v === undefined || v === '' ? '' : String(v));
const ufDe = (v) => una(v).toUpperCase();
/** Sem acento e em minúsculas, para casar nomes de município. */
export const normal = (s) => una(s).normalize('NFD').replace(/[̀-ͯ]/g, '').toLowerCase();

/** '16/02/2026' -> '2026-02-16' (null se não for data válida). */
export function brParaIso(s) {
  const m = /^(\d{2})\/(\d{2})\/(\d{4})$/.exec(una(s));
  if (!m) return null;
  const iso = `${m[3]}-${m[2]}-${m[1]}`;
  const d = new Date(`${iso}T12:00:00Z`);
  return Number.isNaN(d.getTime()) || d.toISOString().slice(0, 10) !== iso ? null : iso;
}

/**
 * Decide os lugares a buscar.
 * linhas: feriados_locais ({ uf, municipio, codigo_ibge }); ufsEmpresas: UFs das empresas;
 * municipios: lista do IBGE ({ codigo_ibge, nome, uf }) para achar o código pelo nome.
 * Devolve { ufs: Set, municipios: Map(codigo_ibge -> { uf, nome }), naoEncontrados: ['Nome/UF'] }.
 */
export function resolverLocais(linhas, ufsEmpresas = [], municipios = []) {
  const ufs = new Set();
  const mapa = new Map();
  const naoEncontrados = [];
  for (const u of ufsEmpresas) if (/^[A-Z]{2}$/.test(ufDe(u))) ufs.add(ufDe(u));
  for (const l of linhas) {
    const uf = ufDe(l.uf);
    if (!/^[A-Z]{2}$/.test(uf)) continue;
    ufs.add(uf);
    const nome = una(l.municipio);
    if (!nome) continue;
    let codigo = ibgeDe(l.codigo_ibge);
    if (!codigo) {
      const achado = municipios.find((m) => ufDe(m.uf) === uf && normal(m.nome) === normal(nome));
      codigo = achado ? ibgeDe(achado.codigo_ibge) : '';
    }
    if (codigo) mapa.set(codigo, { uf, nome });
    else naoEncontrados.push(`${nome}/${uf}`);
  }
  return { ufs, municipios: mapa, naoEncontrados };
}

/** Esfera de um item da fonte, ou null se não for de um lugar buscado. */
function localDoItem(tipoArquivo, item, locais) {
  const uf = ufDe(item.uf);
  const ibge = ibgeDe(item.codigo_ibge);
  if (tipoArquivo === 'nacional' || (tipoArquivo === 'facultativo' && !uf && !ibge)) {
    return { esfera: 'federal', uf: '', municipio: '', codigo_ibge: '' };
  }
  if (ibge) {
    const m = locais.municipios.get(ibge);
    return m ? { esfera: 'municipal', uf: m.uf, municipio: m.nome, codigo_ibge: ibge } : null;
  }
  return uf && locais.ufs.has(uf) ? { esfera: 'estadual', uf, municipio: '', codigo_ibge: '' } : null;
}

/**
 * Converte os arquivos de um ano em registros no formato de feriados_oficiais.
 * dados: { nacional: [...], facultativo: [...], estadual: [...], municipal: [...] } (itens da fonte).
 */
export function registrosDoAno(ano, dados, locais, fonteUrl = (t) => `${BASE}/feriados/${t}/json/${ano}.json`) {
  const out = [];
  const vistos = new Set();
  for (const t of TIPOS) {
    for (const item of dados[t] ?? []) {
      const data = brParaIso(item.data);
      if (!data || !data.startsWith(`${ano}-`)) continue;
      const local = localDoItem(t, item, locais);
      if (!local) continue;
      const bruto = una(item.nome);
      if (!bruto) continue;
      const nome = bruto.length > 140 ? bruto.slice(0, 137) + '…' : bruto;
      const tipo = t === 'facultativo' ? 'ponto_facultativo' : 'feriado';
      const chave = [local.esfera, local.uf, local.codigo_ibge, tipo, normal(nome), data].join('|');
      if (vistos.has(chave)) continue; // a fonte às vezes repete o mesmo feriado no mesmo dia
      vistos.add(chave);
      const desc = una(item.descricao);
      out.push({
        nome, tipo, ...local, data,
        descricao: desc && normal(desc) !== normal(nome) ? desc.slice(0, 1000) : null,
        fonte: 'feriados-brasil', fonte_url: fonteUrl(t),
      });
    }
  }
  return out.sort((a, b) => a.data.localeCompare(b.data) || a.esfera.localeCompare(b.esfera) || a.nome.localeCompare(b.nome));
}

// ---------- rede ----------

async function obter(url) {
  const r = await fetch(url, { headers: { accept: 'application/json', 'user-agent': 'ProjecontTaxManager/1.0 (ingestao feriados)' } });
  if (r.status === 404) return null;
  if (!r.ok) throw new Error(`HTTP ${r.status} em ${url}`);
  return r.json();
}

/** Lista de municípios do IBGE da mesma base ({ codigo_ibge, nome, uf }); só é lida se algum local não tem código. */
async function municipiosIbge() {
  const [estados, municipios] = await Promise.all([
    obter(`${BASE}/localizacao/estados/estados.json`), obter(`${BASE}/localizacao/municipios/municipios.json`),
  ]);
  const ufPorCodigo = new Map((estados ?? []).map((e) => [Number(e.codigo_uf), ufDe(e.uf)]));
  return (municipios ?? []).map((m) => ({ codigo_ibge: m.codigo_ibge, nome: m.nome, uf: ufPorCodigo.get(Number(m.codigo_uf)) ?? '' }));
}

export async function ingerirAno(ano, { linhas = LOCAIS_PADRAO, ufsEmpresas = [] } = {}) {
  const dados = {};
  for (const t of TIPOS) {
    const json = await obter(`${BASE}/feriados/${t}/json/${ano}.json`);
    if (!Array.isArray(json)) throw new Error(`Feriados de ${ano} ainda não publicados na fonte (${t}).`);
    dados[t] = json;
  }
  const precisaIbge = linhas.some((l) => una(l.municipio) && !ibgeDe(l.codigo_ibge));
  const locais = resolverLocais(linhas, ufsEmpresas, precisaIbge ? await municipiosIbge() : []);
  return {
    fonte: `feriados-brasil ${ano}`, ano,
    ufs: [...locais.ufs], municipios: [...locais.municipios.values()].map((m) => `${m.nome}/${m.uf}`),
    naoEncontrados: locais.naoEncontrados,
    registros: registrosDoAno(ano, dados, locais),
  };
}

// ---------- Supabase ----------

function cliente() {
  const url = process.env.SUPABASE_URL;
  const key = process.env.SUPABASE_SERVICE_KEY;
  if (!url || !key) throw new Error('Defina SUPABASE_URL e SUPABASE_SERVICE_KEY para usar --enviar.');
  const h = { apikey: key, 'content-type': 'application/json' };
  if (key.startsWith('eyJ')) h.authorization = `Bearer ${key}`;
  return (p, init) => fetch(`${url}/rest/v1/${p}`, { ...init, headers: { ...h, ...(init?.headers || {}) } });
}

async function lerTudo(rest, caminho) {
  const out = [];
  for (let de = 0; ; de += 1000) {
    const r = await rest(caminho, { headers: { range: `${de}-${de + 999}` } });
    if (!r.ok) throw new Error(`Falha ao ler ${caminho.split('?')[0]}: ${r.status} ${await r.text()}`);
    const pagina = await r.json();
    out.push(...pagina);
    if (pagina.length < 1000) break;
  }
  return out;
}

/** Locais cadastrados + estados das empresas do AM PRO. */
export async function lerLocais(rest = cliente()) {
  const linhas = await lerTudo(rest, 'feriados_locais?select=uf,municipio,codigo_ibge&order=uf');
  const empresas = await lerTudo(rest, 'ampro_empresas?select=uf&ativa=eq.true&uf=neq.&order=uf');
  return { linhas, ufsEmpresas: [...new Set(empresas.map((e) => ufDe(e.uf)))] };
}

const eq = (v) => `eq.${encodeURIComponent(v)}`;

export async function enviar({ fonte, registros }, rest = cliente()) {
  const ing = await (await rest('obrigacoes_ingestoes', {
    method: 'POST', headers: { prefer: 'return=representation' },
    body: JSON.stringify({ fonte, status: 'executando' }),
  })).json();
  const ingestaoId = ing[0].id;
  let novos = 0, alterados = 0, iguais = 0;
  try {
    for (const r of registros) {
      // Já existe o mesmo feriado (lugar + tipo + nome) nessa data?
      const q = `feriados_oficiais?esfera=${eq(r.esfera)}&uf=${eq(r.uf)}&codigo_ibge=${eq(r.codigo_ibge)}&tipo=${eq(r.tipo)}`
        + `&nome=${eq(r.nome)}&data=${eq(r.data)}&select=id,versao,descricao&order=versao.desc&limit=1`;
      const resp = await rest(q);
      if (!resp.ok) throw new Error(`Falha ao consultar "${r.nome}": ${resp.status} ${await resp.text()}`);
      const ex = await resp.json();
      if (ex.length && (ex[0].descricao ?? null) === (r.descricao ?? null)) { iguais++; continue; }
      const versao = ex.length ? ex[0].versao + 1 : 1;
      const res = await rest('feriados_oficiais', {
        method: 'POST',
        body: JSON.stringify({ ...r, versao, status: 'rascunho', substitui_id: ex[0]?.id ?? null, ingestao_id: ingestaoId }),
      });
      if (!res.ok) throw new Error(`Falha ao gravar "${r.nome}" (${r.data}): ${res.status} ${await res.text()}`);
      ex.length ? alterados++ : novos++;
    }
    await rest(`obrigacoes_ingestoes?id=eq.${ingestaoId}`, {
      method: 'PATCH', body: JSON.stringify({ status: 'ok', finalizado_em: new Date().toISOString(), registros_novos: novos, registros_alterados: alterados }),
    });
  } catch (e) {
    await rest(`obrigacoes_ingestoes?id=eq.${ingestaoId}`, {
      method: 'PATCH', body: JSON.stringify({ status: 'erro', finalizado_em: new Date().toISOString(), erro: String(e.message).slice(0, 500) }),
    });
    throw e;
  }
  return { novos, alterados, iguais };
}

// ---------- CLI ----------

if (process.argv[1] === fileURLToPath(import.meta.url)) {
  const arg = (n) => { const i = process.argv.indexOf(`--${n}`); return i > 0 ? process.argv[i + 1] : null; };
  const ano = Number(arg('ano') || new Date().getFullYear());
  const gravar = process.argv.includes('--enviar');
  try {
    const locais = gravar ? await lerLocais() : { linhas: LOCAIS_PADRAO };
    const res = await ingerirAno(ano, locais);
    await mkdir('data', { recursive: true });
    const arq = `data/feriados-${ano}.json`;
    await writeFile(arq, JSON.stringify(res, null, 2));
    console.log(`${res.registros.length} feriados de ${ano} (estados: ${res.ufs.join(', ') || '—'}; municípios: ${res.municipios.join(', ') || '—'}) -> ${arq}`);
    if (res.naoEncontrados.length) console.warn(`Município sem código IBGE encontrado (confira o nome): ${res.naoEncontrados.join(', ')}`);
    if (gravar) console.log('Rascunhos:', await enviar(res));
  } catch (e) {
    console.error(e.message);
    process.exit(1);
  }
}
