import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import { brParaIso, resolverLocais, registrosDoAno, normal, enviar } from './ingestao-feriados.mjs';

const fx = JSON.parse(readFileSync(new URL('./fixtures/feriados-2026.json', import.meta.url), 'utf8'));

// datas
assert.equal(brParaIso('16/02/2026'), '2026-02-16');
assert.equal(brParaIso('31/02/2026'), null);
assert.equal(brParaIso('2026-02-16'), null);
assert.equal(normal('  Manaús '), 'manaus');

// locais: código informado, código achado pelo nome (sem acento/maiúscula), nome que não existe, UF das empresas
const locais = resolverLocais(
  [{ uf: 'AM', municipio: 'Manaus', codigo_ibge: '1302603' }, { uf: 'am', municipio: 'PARINTINS', codigo_ibge: '' },
   { uf: 'AM', municipio: 'Cidade Inventada', codigo_ibge: '' }, { uf: 'XX1', municipio: '' }],
  ['AC', '', 'z1'], fx.municipios);
assert.deepEqual([...locais.ufs].sort(), ['AC', 'AM']);
assert.deepEqual([...locais.municipios.keys()].sort(), ['1302603', '1303403']);
assert.deepEqual(locais.municipios.get('1303403'), { uf: 'AM', nome: 'PARINTINS' });
assert.deepEqual(locais.naoEncontrados, ['Cidade Inventada/AM']);

// registros do ano
const regs = registrosDoAno(2026, fx, locais);
const de = (esfera, f = () => true) => regs.filter((r) => r.esfera === esfera && f(r));
assert.equal(de('federal', (r) => r.tipo === 'feriado').length, 10);
assert.ok(de('federal').some((r) => r.nome === 'Consciência Negra' && r.data === '2026-11-20'));
assert.ok(de('federal').some((r) => r.tipo === 'ponto_facultativo' && r.nome === 'Corpus Christi'));
// estadual: só das UFs buscadas
assert.ok(de('estadual').every((r) => ['AM', 'AC'].includes(r.uf) && r.codigo_ibge === '' && r.municipio === ''));
assert.ok(de('estadual').some((r) => r.uf === 'AM' && r.nome === 'Aniversário do Amazonas' && r.data === '2026-09-05'));
// municipal: só dos municípios buscados (Acrelândia/AC, 1200013, fica de fora mesmo com AC na lista de estados)
assert.ok(de('municipal').every((r) => ['1302603', '1303403'].includes(r.codigo_ibge)));
assert.ok(de('municipal').some((r) => r.municipio === 'Manaus' && r.nome === 'Aniversário de Manaus' && r.data === '2026-10-24'));
assert.equal(de('municipal', (r) => r.codigo_ibge === '1303403').length, 2);
// ponto facultativo municipal de outra cidade (Jundiaí/SP) e estadual de outra UF (GO) ficam de fora
assert.ok(!regs.some((r) => r.uf === 'SP' || r.uf === 'GO' || r.uf === 'MT'));
// formato de cada registro
for (const r of regs) {
  assert.match(r.data, /^2026-\d{2}-\d{2}$/);
  assert.equal(r.fonte, 'feriados-brasil');
  assert.ok(r.fonte_url.startsWith('https://raw.githubusercontent.com/joaopbini/feriados-brasil/'));
  assert.equal(r.esfera === 'federal', r.uf === '');
  assert.equal(r.esfera === 'municipal', r.codigo_ibge !== '');
  assert.ok(r.nome.length <= 140);
}
// descrição igual ao nome não é repetida
assert.ok(regs.every((r) => r.descricao === null || normal(r.descricao) !== normal(r.nome)));
// a fonte repetida no mesmo dia vira um registro só; outro ano é ignorado
const dup = registrosDoAno(2026, { nacional: [fx.nacional[0], fx.nacional[0], { ...fx.nacional[0], data: '01/01/2025' }] }, locais);
assert.equal(dup.length, 1);

// enviar: igual = ignora; descrição mudou = versão 2 apontando para a anterior; novo = versão 1; registro de execução
const chamadas = [];
const existentes = { 'Ano Novo': [{ id: 'a1', versao: 1, descricao: 'x' }], Natal: [{ id: 'n1', versao: 1, descricao: null }] };
const rest = async (p, init = {}) => {
  chamadas.push({ p, init });
  const json = (v) => ({ ok: true, json: async () => v, text: async () => '' });
  if (p === 'obrigacoes_ingestoes') return json([{ id: 'ing1' }]);
  if (p.startsWith('obrigacoes_ingestoes?')) return json(null);
  if (p.startsWith('feriados_oficiais?')) {
    assert.match(p, /esfera=eq\.federal&uf=eq\.&codigo_ibge=eq\.&tipo=eq\.feriado/);
    const nome = decodeURIComponent(/nome=eq\.([^&]*)/.exec(p)[1]);
    return json(existentes[nome] ?? []);
  }
  if (p === 'feriados_oficiais') return json(null);
  throw new Error(p);
};
const base = { tipo: 'feriado', esfera: 'federal', uf: '', municipio: '', codigo_ibge: '', fonte: 'feriados-brasil', fonte_url: 'u' };
const res = await enviar({ fonte: 'f', registros: [
  { ...base, nome: 'Ano Novo', data: '2026-01-01', descricao: 'y' },
  { ...base, nome: 'Natal', data: '2026-12-25', descricao: null },
  { ...base, nome: 'Dia de Finados', data: '2026-11-02', descricao: null },
] }, rest);
assert.deepEqual(res, { novos: 1, alterados: 1, iguais: 1 });
const gravados = chamadas.filter((c) => c.p === 'feriados_oficiais').map((c) => JSON.parse(c.init.body));
assert.deepEqual(gravados.map((g) => [g.nome, g.versao, g.substitui_id, g.status, g.ingestao_id]),
  [['Ano Novo', 2, 'a1', 'rascunho', 'ing1'], ['Dia de Finados', 1, null, 'rascunho', 'ing1']]);
const fim = JSON.parse(chamadas.at(-1).init.body);
assert.deepEqual([fim.status, fim.registros_novos, fim.registros_alterados], ['ok', 1, 1]);

// falha ao gravar fecha a execução como erro e propaga
const restFalha = async (p, init = {}) => {
  chamadas.push({ p, init });
  if (p === 'obrigacoes_ingestoes') return { ok: true, json: async () => [{ id: 'ing2' }] };
  if (p.startsWith('feriados_oficiais?')) return { ok: true, json: async () => [] };
  if (p === 'feriados_oficiais') return { ok: false, status: 409, text: async () => 'conflito' };
  return { ok: true, json: async () => null };
};
await assert.rejects(enviar({ fonte: 'f', registros: [{ ...base, nome: 'X', data: '2026-01-02', descricao: null }] }, restFalha), /Falha ao gravar "X"/);
assert.equal(JSON.parse(chamadas.at(-1).init.body).status, 'erro');
console.log('ok');
