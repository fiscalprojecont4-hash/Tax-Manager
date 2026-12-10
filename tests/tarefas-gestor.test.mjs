// Visão do gestor geral: gestor_fiscal em várias equipes lê e grava tarefas de todas.  Rodar: node tests/tarefas-gestor.test.mjs
import assert from 'node:assert/strict';
import { contextoEquipe, criarSincronizador, sincronizarTarefas, resolverDelegado, membrosDaEquipe } from '../js/tarefas-db.js';

const G = 'gestor', A = 'ana', B = 'bia';
const tabelas = {
  membros_equipe: [
    { equipe_id: 'eqA', usuario_id: A, papel: 'analista', ativo: true, equipes: { nome: 'Equipe Alpha' } },
    { equipe_id: 'eqA', usuario_id: A, papel: 'gestor_fiscal', ativo: true, equipes: { nome: 'Equipe Alpha' } },
    { equipe_id: 'eqB', usuario_id: B, papel: 'analista', ativo: true, equipes: { nome: 'Equipe Beta' } },
    { equipe_id: 'eqB', usuario_id: G, papel: 'gestor_fiscal', ativo: true, equipes: { nome: 'Equipe Beta' } },
    { equipe_id: 'eqA', usuario_id: G, papel: 'gestor_fiscal', ativo: true, equipes: { nome: 'Equipe Alpha' } },
  ],
  perfis: [{ id: A, nome: 'Ana', email: 'ana@x.com' }, { id: B, nome: 'Bia', email: 'bia@x.com' }],
  tarefas: [
    { id: 't1', equipe_id: 'eqA', titulo: 'Da Alpha', tipo: 'operacional', prioridade: 'normal', status: 'pendente', empresa: 'Interno', requerente: '', responsavel_id: null, delegado_nome: 'Carla', prazo: '2026-12-10', criado_em: '2026-12-01T12:00:00Z' },
    { id: 't2', equipe_id: 'eqB', titulo: 'Da Beta', tipo: 'operacional', prioridade: 'alta', status: 'pendente', empresa: 'Interno', requerente: '', responsavel_id: null, delegado_nome: null, prazo: '2026-12-11', criado_em: '2026-12-01T12:00:00Z' },
    { id: 't3', equipe_id: 'eqC', titulo: 'De equipe que ele não gere', tipo: 'operacional', prioridade: 'alta', status: 'pendente', empresa: 'Interno', requerente: '', responsavel_id: null, delegado_nome: null, prazo: '2026-12-11', criado_em: '2026-12-01T12:00:00Z' },
  ],
};
function qb(nome) {
  let linhas = tabelas[nome], op = 'select';
  const q = {
    select() { return q; }, order() { return q; },
    eq(c, v) { linhas = linhas.filter(r => r[c] === v); return q; },
    in(c, vs) { linhas = linhas.filter(r => vs.includes(r[c])); return op === 'delete' ? Promise.resolve({ error: null }) : q; },
    range(a, b) { return Promise.resolve({ data: linhas.slice(a, b + 1), error: null }); },
    upsert(rows) { for (const r of rows) { const i = tabelas[nome].findIndex(x => x.id === r.id); const novo = { criado_em: '2026-12-10T12:00:00Z', ...(i >= 0 ? tabelas[nome][i] : {}), ...r };
      if (i >= 0) tabelas[nome][i] = novo; else tabelas[nome].push(novo); } return Promise.resolve({ error: null }); },
    delete() { op = 'delete'; return q; },
    then(res) { return Promise.resolve({ data: linhas, error: null }).then(res); },
  };
  return q;
}
const amPro = [{ equipe_id: 'eqA', nome: 'Carla', usuario: 'c1' }, { equipe_id: 'eqB', nome: 'Diego', usuario: 'd1' }];
const supabase = { auth: { getSession: async () => ({ data: { session: { user: { id: G } } } }) }, from: qb,
  rpc: async () => ({ data: amPro, error: null }) };

const ctx = await contextoEquipe(supabase);
assert.equal(ctx.gestorGeral, true);
assert.deepEqual(ctx.equipes.map(e => e.nome), ['Equipe Alpha', 'Equipe Beta']);
assert.deepEqual(ctx.equipes.map(e => e.analistas.map(a => a.nome)), [['Ana'], ['Bia']]);
assert.deepEqual(membrosDaEquipe(ctx, 'eqA').map(m => m.nome), ['Ana', 'Carla']);
assert.deepEqual(membrosDaEquipe(ctx, 'eqB').map(m => m.nome), ['Bia', 'Diego']);
assert.equal(resolverDelegado(ctx, 'diego', 'eqA'), 'Sem delegado'); // Diego é da Beta
assert.equal(resolverDelegado(ctx, 'diego', 'eqB'), 'Diego');

const lista = await sincronizarTarefas(supabase, ctx);
assert.deepEqual(lista.map(t => [t.id, t.equipeId]), [['t1', 'eqA'], ['t2', 'eqB']]); // só as equipes que ele gere
assert.equal(lista[0].delegadoPara, 'Carla');

// cria uma tarefa para a analista da Beta
const sync = criarSincronizador(supabase, ctx, lista);
lista.push({ id: 'n1', equipeId: 'eqB', tarefa: 'Nova do gestor', tipo: 'operacional', prioridade: 'normal', status: 'pendente', empresa: 'Interno', requerente: '',
  delegadoPara: 'Bia', prazo: '2026-12-12', observacoes: '', notificar: '' });
await sync.enviar(lista);
const nova = tabelas.tarefas.find(t => t.id === 'n1');
assert.equal(nova.equipe_id, 'eqB');
assert.equal(nova.responsavel_id, B);
assert.equal(tabelas.tarefas.find(t => t.id === 't1').equipe_id, 'eqA'); // as outras continuam na equipe delas
console.log('tarefas-gestor: ok');
