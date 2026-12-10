// Painel AM PRO, visão do gestor: soma por analista e grade obrigação × analista.  Rodar: node tests/ampro-gestor.test.mjs
import assert from 'node:assert/strict';
globalThis.document = { getElementById: () => null };
const { porAnalista, matrizObrigacoes, rotuloAnalista } = await import('../js/ampro-painel.js');

const equipes = [{ id: 'a', nome: 'Equipe Alpha', analistas: [{ nome: 'Jhonathan' }] }, { id: 'b', nome: 'Equipe Beta', analistas: [] }];
assert.equal(rotuloAnalista(equipes[0]), 'Jhonathan');
assert.equal(rotuloAnalista(equipes[1]), 'Beta'); // sem analista com login: nome da equipe

const pa = porAnalista([
  { equipe_id: 'a', membro: 'Ana', aplicaveis: 10, concluidas: 6, no_prazo: 5, fora_prazo: 1, atrasadas: 2 },
  { equipe_id: 'a', membro: 'Bia', aplicaveis: 5, concluidas: 5, no_prazo: 4, fora_prazo: 0, atrasadas: 0 },
  { equipe_id: 'b', membro: 'Caio', aplicaveis: 8, concluidas: 2, no_prazo: 2, fora_prazo: 0, atrasadas: 3 },
  { equipe_id: 'x', membro: 'De fora', aplicaveis: 99, concluidas: 99, no_prazo: 99, fora_prazo: 0, atrasadas: 0 },
], equipes);
assert.deepEqual(pa.map(x => [x.membro, x.aplicaveis, x.concluidas, x.no_prazo, x.fora_prazo, x.atrasadas]),
  [['Jhonathan', 15, 11, 9, 1, 2], ['Beta', 8, 2, 2, 0, 3]]);

const mx = matrizObrigacoes([
  { equipe_id: 'a', tarefa_nome: 'DCTFWeb', status: 'done' }, { equipe_id: 'a', tarefa_nome: 'DCTFWeb', status: 'pending' },
  { equipe_id: 'b', tarefa_nome: 'DCTFWeb', status: 'done' }, { equipe_id: 'b', tarefa_nome: 'DCTFWeb', status: 'not_applicable' },
  { equipe_id: 'a', tarefa_nome: '', tarefa_chave: 'GIA', status: 'done' },
], equipes);
assert.deepEqual(mx.map(l => [l.obrigacao, l.total]), [['DCTFWeb', 3], ['GIA', 1]]);
assert.deepEqual(mx[0].por, { a: { aplicaveis: 2, concluidas: 1 }, b: { aplicaveis: 1, concluidas: 1 } });
assert.deepEqual(mx[1].por.b, { aplicaveis: 0, concluidas: 0 });
console.log('ampro-gestor: ok');
