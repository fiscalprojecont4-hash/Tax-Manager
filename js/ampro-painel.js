import { instalarAtualizacaoAmpro } from './ampro-refresh.js';
import { contextoEquipe } from './tarefas-db.js';
// Painel AM PRO no dashboard: lê o espelho gravado pela integração (ampro_obrigacoes) via RPC.
// O isolamento por equipe vem do RLS: analista vê só a sua equipe; gestor/admin vê todas.
// Cada pessoa escolhe a métrica de cada bloco (botão direito ou botão ⋯); a escolha fica salva neste navegador.

// Meta de conclusão (%) — valor provisório; o contrato do AM PRO não envia meta.
export const META_CONCLUSAO = 90;
const ATUALIZA_A_CADA_MS = 3_600_000; // o AM PRO atualiza a leitura de hora em hora
const CONFERE_A_CADA_MS = 60_000;      // vira o mês na hora: confere o relógio a cada minuto
const TROCA_DO_HERO_MS = 9_000;

const fmt = new Intl.NumberFormat('pt-BR');
const $ = (id) => document.getElementById(id);
const n = (v) => fmt.format(v || 0);

export function consolidar(linhas) {
  const t = { total: 0, aplicaveis: 0, concluidas: 0, vencidas: 0, em_risco: 0, impedimentos: 0, ultima_sync: null };
  for (const l of linhas) {
    for (const k of ['total', 'aplicaveis', 'concluidas', 'vencidas', 'em_risco', 'impedimentos']) t[k] += l[k] || 0;
    if (l.ultima_sync && (!t.ultima_sync || l.ultima_sync > t.ultima_sync)) t.ultima_sync = l.ultima_sync;
  }
  t.pct = t.aplicaveis ? Math.round((t.concluidas / t.aplicaveis) * 100) : 0;
  return t;
}

/** Junta as linhas (equipe × membro) por membro. */
export function porMembro(linhas) {
  const m = new Map();
  for (const l of linhas) {
    const x = m.get(l.membro) || { membro: l.membro, aplicaveis: 0, concluidas: 0, no_prazo: 0, fora_prazo: 0, atrasadas: 0 };
    for (const k of ['aplicaveis', 'concluidas', 'no_prazo', 'fora_prazo', 'atrasadas']) x[k] += l[k] || 0;
    m.set(l.membro, x);
  }
  return [...m.values()].filter(x => x.aplicaveis > 0 || x.concluidas > 0);
}

// ---------- visão do gestor geral: os analistas no lugar dos membros ----------
const nomeCurto = (e) => String(e?.nome || '').replace(/^Equipe\s+/i, '');
/** Rótulo do analista de uma equipe ("Jhonathan"), ou o nome curto da equipe se ela não tiver analista com login. */
export function rotuloAnalista(equipe) {
  return (equipe?.analistas || []).map(a => a.nome).join(', ') || nomeCurto(equipe) || 'Equipe';
}

/** Soma as linhas de ampro_por_membro por equipe: uma linha por analista, na ordem das equipes. */
export function porAnalista(linhas, equipes) {
  return equipes.map((e) => {
    const x = { equipe_id: e.id, membro: rotuloAnalista(e), equipe: nomeCurto(e), aplicaveis: 0, concluidas: 0, no_prazo: 0, fora_prazo: 0, atrasadas: 0 };
    for (const l of linhas) if (l.equipe_id === e.id) for (const k of ['aplicaveis', 'concluidas', 'no_prazo', 'fora_prazo', 'atrasadas']) x[k] += l[k] || 0;
    return x;
  });
}

/** Obrigação × equipe a partir das linhas cruas de ampro_obrigacoes. Ordena pelas obrigações com mais itens aplicáveis. */
export function matrizObrigacoes(linhas, equipes) {
  const m = new Map();
  for (const o of linhas) {
    if (o.status === 'not_applicable') continue;
    const nome = (o.tarefa_nome || '').trim() || (o.tarefa_chave || '').trim() || 'Sem nome';
    const lin = m.get(nome) || { obrigacao: nome, total: 0, por: Object.fromEntries(equipes.map(e => [e.id, { aplicaveis: 0, concluidas: 0 }])) };
    const c = lin.por[o.equipe_id];
    if (!c) continue;
    c.aplicaveis++; lin.total++;
    if (o.status === 'done') c.concluidas++;
    m.set(nome, lin);
  }
  return [...m.values()].sort((a, b) => b.total - a.total || a.obrigacao.localeCompare(b.obrigacao, 'pt-BR'));
}

async function lerObrigacoesDoCiclo(supabase, ciclo) {
  const out = [];
  for (let de = 0; ; de += 1000) {
    const { data, error } = await supabase.from('ampro_obrigacoes').select('equipe_id,tarefa_nome,tarefa_chave,status')
      .eq('ciclo', ciclo).order('equipe_id').order('externo_id').range(de, de + 999);
    if (error) throw error;
    out.push(...data);
    if (data.length < 1000) break;
  }
  return out;
}

// Métricas que podem ocupar um bloco. Cada uma devolve { valor, sub, rotulo } a partir do estado carregado.
export const METRICAS = {
  sync: {
    nome: 'Sincronização',
    calc: (d) => {
      const u = d.t.ultima_sync;
      if (!u) return { valor: '—', sub: d.equipesTxt, rotulo: 'Sincronização' };
      const dt = new Date(u), o = { timeZone: 'America/Manaus' };
      return { valor: dt.toLocaleTimeString('pt-BR', { ...o, hour: '2-digit', minute: '2-digit' }),
               sub: `${dt.toLocaleDateString('pt-BR', { ...o, day: '2-digit', month: '2-digit' })} (Manaus) · ${d.equipesTxt}`, rotulo: 'Última sincronização' };
    },
  },
  concluidas: { nome: 'Tarefas concluídas', calc: (d) => ({ valor: n(d.t.concluidas), sub: `de ${n(d.t.aplicaveis)} · ${d.t.pct}%`, rotulo: 'Tarefas concluídas' }) },
  risco: { nome: 'Tarefas em risco de atraso', calc: (d) => ({ valor: n(d.t.em_risco), sub: `${n(d.t.vencidas)} vencidas · ${n(d.t.impedimentos)} com impedimento`, rotulo: 'Tarefas em risco de atraso' }) },
  atrasadas: { nome: 'Obrigações em atraso', calc: (d) => ({ valor: n(d.t.vencidas), sub: `de ${n(d.t.aplicaveis)} aplicáveis`, rotulo: 'Obrigações em atraso' }) },
  meta: { nome: 'Meta batida', calc: (d) => ({ valor: d.t.pct >= META_CONCLUSAO ? 'Sim' : 'Não', sub: `${d.t.pct}% de ${META_CONCLUSAO}% (provisória)`, rotulo: 'Meta batida' }) },
  entrega_membro: {
    nome: 'Entrega por membro (no prazo)',
    calc: (d) => {
      // Só contam entregas dentro do prazo; do maior para o menor.
      const l = d.membros.filter(x => x.no_prazo > 0).sort((a, b) => b.no_prazo - a.no_prazo || a.membro.localeCompare(b.membro, 'pt-BR'));
      const top = d.top || 3;
      return { lista: l.slice(0, top).map(x => ({ nome: x.membro, n: x.no_prazo })), valor: '—', sub: 'Somente entregas no prazo', rotulo: `Ranking de entregas · Top ${top}` };
    },
  },
  top_prazo: {
    nome: 'Quem mais entregou no prazo',
    calc: (d) => {
      const l = d.membros.slice().sort((a, b) => b.no_prazo - a.no_prazo || b.concluidas - a.concluidas);
      if (!l.length || !l[0].no_prazo) return { valor: '—', sub: 'Nenhuma entrega no prazo ainda', rotulo: 'Mais entregas no prazo', texto: true };
      return { valor: l[0].membro, sub: `${n(l[0].no_prazo)} entregas no prazo`, rotulo: 'Mais entregas no prazo', texto: true };
    },
  },
  fora_prazo: {
    nome: 'Entregas fora do prazo',
    calc: (d) => {
      const fora = d.membros.reduce((s, x) => s + x.fora_prazo, 0), no = d.membros.reduce((s, x) => s + x.no_prazo, 0);
      return { valor: n(fora), sub: fora + no ? `${Math.round((fora / (fora + no)) * 100)}% das entregas` : 'Sem entregas medidas', rotulo: 'Entregas fora do prazo' };
    },
  },
};
const PADRAO = { s1: 'concluidas', s4: 'sync', s2: 'risco', s3: 'meta', hero: 'geral' };

const estado = { gestor: null, nViews: 2, dados: null, escolhas: { ...PADRAO }, top: 3, supabase: null, chave: 'tm.ap.escolhas', ligado: false, heroVista: 0, timer: null };

function lerEscolhas() {
  try {
    const o = JSON.parse(localStorage.getItem(estado.chave) || '{}');
    for (const k of Object.keys(PADRAO)) if (k === 'hero' ? (o[k] === 'geral' || METRICAS[o[k]]) : METRICAS[o[k]]) estado.escolhas[k] = o[k];
    if ([1, 2, 3].includes(o.top)) estado.top = o.top;
  } catch { /* storage bloqueado ou corrompido: segue com o padrão */ }
}
function salvarEscolhas() { try { localStorage.setItem(estado.chave, JSON.stringify({ ...estado.escolhas, top: estado.top })); } catch { /* ignora */ } }

/**
 * Competência OPERACIONAL do painel: o mês de hoje (fuso de Manaus), que é o ciclo em que as obrigações estão sendo
 * entregues. A competência FISCAL a que elas se referem é a do mês anterior (em novembro, operacional 11/2026 e
 * fiscal 10/2026). No dia 1º o painel passa sozinho para o mês novo.
 */
function mesAtual() {
  const p = new Intl.DateTimeFormat('en-CA', { timeZone: 'America/Manaus', year: 'numeric', month: '2-digit' }).formatToParts(new Date());
  return `${p.find(x => x.type === 'year').value}-${p.find(x => x.type === 'month').value}`;
}

/** Competência fiscal (mês anterior) de um ciclo operacional AAAA-MM. */
function cicloFiscal(c) {
  let [a, m] = c.split('-').map(Number); m -= 1; if (m === 0) { m = 12; a -= 1; }
  return `${String(m).padStart(2, '0')}/${a}`;
}

function cicloRotulo(c) { const [a, m] = c.split('-'); return `${m}/${a}`; }
function quando(iso) {
  return new Date(iso).toLocaleString('pt-BR', { timeZone: 'America/Manaus', day: '2-digit', month: '2-digit', hour: '2-digit', minute: '2-digit' });
}
function html(s) { return String(s).replace(/[&<>"']/g, (c) => ({ '&': '&amp;', '<': '&lt;', '>': '&gt;', '"': '&quot;', "'": '&#39;' }[c])); }

function pintarBloco(el, m) {
  let ol = el.querySelector('.ap-lista');
  if (!ol) { ol = document.createElement('ol'); ol.className = 'ap-lista'; el.querySelector('.ap-value').after(ol); }
  ol.hidden = !m.lista;
  el.querySelector('.ap-value').hidden = !!m.lista;
  ol.innerHTML = m.lista ? (m.lista.length
    ? m.lista.map((x, i) => `<li><span class="ap-lista-pos">${i + 1}</span><span class="ap-lista-nome" title="${html(x.nome)}">${html(x.nome)}</span><b>${n(x.n)}</b></li>`).join('')
    : '<li class="ap-lista-vazio">Nenhuma entrega no prazo ainda</li>') : '';
  el.querySelector('.ap-value').textContent = m.valor;
  el.querySelector('.ap-value').classList.toggle('ap-value-txt', !!m.texto);
  el.querySelector('.ap-sub').textContent = m.sub;
  el.querySelector('.ap-label').textContent = m.rotulo;
}

function pintarProgresso(lista) {
  const ul = $('apProgresso');
  if (!lista.length) { ul.innerHTML = '<li class="ap-prog-vazio">Sem obrigações neste ciclo.</li>'; return; }
  ul.innerHTML = lista.slice(0, 6).map((o) => {
    const pct = o.aplicaveis ? Math.round((o.concluidas / o.aplicaveis) * 100) : 0;
    return `<li><div class="ap-prog-topo"><span class="ap-prog-nome" title="${html(o.obrigacao)}">${html(o.obrigacao)}</span>
      <span class="ap-prog-num">${n(o.concluidas)}/${n(o.aplicaveis)} · ${pct}%${o.atrasadas ? ` · <b>${n(o.atrasadas)} em atraso</b>` : ''}</span></div>
      <div class="ap-barra" role="progressbar" aria-valuenow="${pct}" aria-valuemin="0" aria-valuemax="100" aria-label="${html(o.obrigacao)}"><span style="width:${pct}%"></span></div></li>`;
  }).join('');
  $('apProgMais').textContent = lista.length > 6 ? `+ ${lista.length - 6} ${lista.length - 6 === 1 ? 'obrigação' : 'obrigações'}` : '';
}

function pintarAnalistas(lista) {
  const ul = $('apProgresso');
  if (!lista.length) { ul.innerHTML = '<li class="ap-prog-vazio">Sem obrigações neste ciclo.</li>'; return; }
  const p = (a, b) => (b ? Math.round((a / b) * 100) : 0);
  ul.innerHTML = lista.map((x) => {
    const pct = p(x.concluidas, x.aplicaveis);
    const semData = Math.max(0, x.concluidas - x.no_prazo - x.fora_prazo); // concluída sem data para medir o prazo: conta como no prazo na barra
    const pendentes = Math.max(0, x.aplicaveis - x.concluidas);
    return `<li><div class="ap-prog-topo"><span class="ap-prog-nome" title="${html(x.membro)} · ${html(x.equipe)}">${html(x.membro)} <span class="ap-an-eq">· ${html(x.equipe)}</span></span>
      <span class="ap-prog-num">${n(x.concluidas)}/${n(x.aplicaveis)} · ${pct}%${x.atrasadas ? ` · <b>${n(x.atrasadas)} em atraso</b>` : ''}</span></div>
      <div class="ap-barra ap-barra-dupla" role="progressbar" aria-valuenow="${pct}" aria-valuemin="0" aria-valuemax="100" aria-label="${html(x.membro)}">
        <span style="width:${p(x.no_prazo + semData, x.aplicaveis)}%"></span><span class="ap-fora" style="width:${p(x.fora_prazo, x.aplicaveis)}%"></span></div>
      <p class="ap-an-det">${n(x.no_prazo + semData)} no prazo · ${n(x.fora_prazo)} fora do prazo · ${n(pendentes)} pendentes</p></li>`;
  }).join('');
  $('apProgMais').innerHTML = '<span class="ap-leg"><i></i>Entregue no prazo</span><span class="ap-leg"><i class="ap-fora"></i>Entregue fora do prazo</span>';
}

function pintarMatriz(linhas) {
  const t = $('apMatriz');
  if (!t) return;
  const eqs = estado.gestor.equipes;
  if (!linhas) { t.innerHTML = '<tr><td class="ap-prog-vazio">Não foi possível ler as obrigações.</td></tr>'; $('apMxMais').textContent = ''; return; }
  if (!linhas.length) { t.innerHTML = '<tr><td class="ap-prog-vazio">Sem obrigações neste ciclo.</td></tr>'; $('apMxMais').textContent = ''; return; }
  const MAX = 5;
  t.innerHTML = `<thead><tr><th>Obrigação</th>${eqs.map(e => `<th title="${html(e.nome)}">${html(rotuloAnalista(e))}</th>`).join('')}</tr></thead><tbody>` +
    linhas.slice(0, MAX).map(l => `<tr><td title="${html(l.obrigacao)}">${html(l.obrigacao)}</td>${eqs.map((e) => {
      const c = l.por[e.id];
      if (!c.aplicaveis) return '<td class="ap-mx-na">—</td>';
      const pct = Math.round((c.concluidas / c.aplicaveis) * 100);
      return `<td><span class="ap-mx-cel" style="--p:${pct}">${pct}%</span><small>${n(c.concluidas)}/${n(c.aplicaveis)}</small></td>`;
    }).join('')}</tr>`).join('') + '</tbody>';
  $('apMxMais').textContent = linhas.length > MAX ? `+ ${linhas.length - MAX} ${linhas.length - MAX === 1 ? 'obrigação' : 'obrigações'}` : '';
}

function pintar() {
  const d = estado.dados;
  if (!d) return;
  d.top = estado.top;
  document.querySelectorAll('.ap-slot').forEach((el) => pintarBloco(el, METRICAS[estado.escolhas[el.dataset.slot]].calc(d)));
  const geral = estado.escolhas.hero === 'geral';
  $('apIntro').hidden = !geral;
  $('apHeroMetrica').hidden = geral;
  if (!geral) pintarBloco($('apHeroMetrica'), METRICAS[estado.escolhas.hero].calc(d));
  if (estado.gestor) { pintarAnalistas(d.analistas); pintarMatriz(d.matriz); } else pintarProgresso(d.obrigacoes);
}

function vazio(msg, tag) {
  estado.dados = null;
  $('apTag').textContent = tag;
  $('apDot')?.classList.remove('ap-on');
  document.querySelectorAll('.ap-slot').forEach((el) => pintarBloco(el, { valor: '—', sub: estado.escolhas[el.dataset.slot] === 'sync' ? msg : '', rotulo: METRICAS[estado.escolhas[el.dataset.slot]].nome }));
  $('apProgresso').innerHTML = `<li class="ap-prog-vazio">${html(msg)}</li>`;
  $('apProgMais').textContent = '';
  if ($('apMatriz')) { $('apMatriz').innerHTML = `<tr><td class="ap-prog-vazio">${html(msg)}</td></tr>`; $('apMxMais').textContent = ''; }
}

async function atualizar() {
  const supabase = estado.supabase;
  try {
    const sel = $('apCiclo');
    const { data: ciclos, error: e1 } = await supabase.rpc('ampro_ciclos');
    if (e1) throw e1;
    if (!ciclos?.length) { estado.ultimaLeitura = Date.now(); estado.mesLido = mesAtual(); vazio('Nenhum dado recebido do AM PRO ainda.', 'AM PRO · aguardando primeira sincronização'); return; }
    const hoje = mesAtual();
    // A competência acompanha o calendário: na virada do mês volta sozinha para a do mês anterior, mesmo que alguém tenha escolhido outra.
    if (estado.escolhaManual && estado.mesDaEscolha !== hoje) estado.escolhaManual = false;
    const comDados = ciclos.map(c => c.ciclo);
    const lista = [...new Set([hoje, ...comDados])].sort().reverse();
    if (lista.join() !== [...sel.options].map(o => o.value).join()) {
      sel.innerHTML = '';
      for (const c of lista) sel.add(new Option(cicloRotulo(c), c));
    }
    let ciclo;
    if (estado.escolhaManual && lista.includes(sel.value)) ciclo = sel.value;
    else ciclo = comDados.includes(hoje) ? hoje : comDados[0]; // mês ainda sem envio do AM PRO: mostra o último que chegou
    sel.value = ciclo;
    sel.title = `Competência operacional ${cicloRotulo(ciclo)} · competência fiscal ${cicloFiscal(ciclo)}`;
    estado.ultimaLeitura = Date.now();
    estado.mesLido = hoje;
    const aguardando = !estado.escolhaManual && ciclo !== hoje ? ` · aguardando ${cicloRotulo(hoje)}` : '';
    const [r, m, o] = await Promise.all([
      supabase.rpc('ampro_resumo', { p_ciclo: ciclo }),
      supabase.rpc('ampro_por_membro', { p_ciclo: ciclo }),
      supabase.rpc('ampro_por_obrigacao', { p_ciclo: ciclo }),
    ]);
    if (r.error) throw r.error;
    if (!r.data?.length) { vazio('Sem dados para este ciclo.', 'AM PRO · sem dados no ciclo'); return; }
    estado.dados = { top: estado.top, t: consolidar(r.data), membros: m.error ? [] : porMembro(m.data || []), obrigacoes: o.error ? [] : (o.data || []),
      equipesTxt: r.data.map((l) => `${l.equipe_nome}: ${l.concluidas}/${l.aplicaveis}`).join(' · ') };
    if (estado.gestor) {
      // gestor geral: os analistas ocupam o lugar dos membros (progresso, ranking e "quem mais entregou")
      const eqs = estado.gestor.equipes;
      estado.dados.analistas = m.error ? [] : porAnalista(m.data || [], eqs).filter(x => x.aplicaveis > 0 || x.concluidas > 0);
      estado.dados.membros = estado.dados.analistas;
      estado.dados.equipesTxt = r.data.map((l) => `${rotuloAnalista(eqs.find(e => e.id === l.equipe_id)) || l.equipe_nome}: ${l.concluidas}/${l.aplicaveis}`).join(' · ');
      try { estado.dados.matriz = matrizObrigacoes(await lerObrigacoesDoCiclo(supabase, ciclo), eqs); }
      catch (e) { console.warn('AM PRO painel (matriz):', e?.message || e); estado.dados.matriz = null; }
    }
    $('apTag').textContent = `AM PRO · conectado${aguardando}`;
    $('apDot')?.classList.add('ap-on');
    pintar();
  } catch (err) {
    console.error('AM PRO painel:', err);
    if (!estado.dados) vazio('Não foi possível ler os dados do AM PRO.', 'AM PRO · erro de leitura');
    return false;
  }
}

// ---------- menu de escolha da métrica (botão direito ou botão ⋯) ----------
let menu = null;
let menuAbertoEm = 0;
function fecharMenu() { menu?.remove(); menu = null; }

function abrirMenu(slot, x, y, origem) {
  fecharMenu();
  const atual = estado.escolhas[slot];
  const opcoes = Object.entries(METRICAS).map(([k, v]) => [k, v.nome]);
  if (slot === 'hero') opcoes.unshift(['geral', 'Visão geral do AM PRO']);
  menu = document.createElement('div');
  menu.className = 'ap-menu'; menu.setAttribute('role', 'menu'); menu.setAttribute('aria-label', 'Escolher o que mostrar neste bloco');
  menu.innerHTML = `<p class="ap-menu-tit">O que mostrar aqui</p>` + opcoes.map(([k, nome]) =>
    `<button type="button" role="menuitemradio" aria-checked="${k === atual}" data-k="${k}">${html(nome)}</button>`).join('') +
    `<p class="ap-menu-tit">Ranking de entregas no prazo</p><div class="ap-top" role="group" aria-label="Posições do ranking">` +
    [1, 2, 3].map(t => `<button type="button" role="menuitemradio" aria-checked="${t === estado.top}" data-top="${t}">Top ${t}</button>`).join('') + `</div>` +
    `<button type="button" class="ap-menu-reset" data-k="__padrao">Restaurar padrão</button>`;
  document.body.appendChild(menu);
  const w = menu.offsetWidth, h = menu.offsetHeight;
  menu.style.left = `${Math.max(8, Math.min(x, window.innerWidth - w - 8))}px`;
  menu.style.top = `${Math.max(8, Math.min(y, window.innerHeight - h - 8))}px`;
  menu.addEventListener('click', (e) => {
    const t = e.target.closest('[data-top]');
    if (t) { estado.top = Number(t.dataset.top); salvarEscolhas(); pintar(); fecharMenu(); origem?.focus(); return; }
    const b = e.target.closest('[data-k]');
    if (!b) return;
    estado.escolhas[slot] = b.dataset.k === '__padrao' ? PADRAO[slot] : b.dataset.k;
    salvarEscolhas(); pintar(); fecharMenu(); origem?.focus();
  });
  menu.addEventListener('keydown', (e) => {
    const itens = [...menu.querySelectorAll('button')], i = itens.indexOf(document.activeElement);
    if (e.key === 'ArrowDown') { e.preventDefault(); itens[(i + 1) % itens.length].focus({ preventScroll: true }); }
    else if (e.key === 'ArrowUp') { e.preventDefault(); itens[(i - 1 + itens.length) % itens.length].focus({ preventScroll: true }); }
    else if (e.key === 'Escape') { fecharMenu(); origem?.focus(); }
  });
  menuAbertoEm = Date.now();
  (menu.querySelector('[aria-checked="true"]') || menu.querySelector('button')).focus({ preventScroll: true });
}

function instalarMenus() {
  document.querySelectorAll('[data-slot]').forEach((el) => {
    el.addEventListener('contextmenu', (e) => { e.preventDefault(); abrirMenu(el.dataset.slot, e.clientX, e.clientY, el); });
    const b = el.querySelector('.ap-opt');
    b?.addEventListener('click', (e) => { e.stopPropagation(); const r = b.getBoundingClientRect(); abrirMenu(el.dataset.slot, r.left, r.bottom + 4, b); });
  });
  document.addEventListener('click', (e) => { if (menu && !menu.contains(e.target)) fecharMenu(); });
  document.addEventListener('keydown', (e) => { if (e.key === 'Escape') fecharMenu(); });
  window.addEventListener('scroll', () => { if (Date.now() - menuAbertoEm > 500) fecharMenu(); }, { passive: true });
}

// ---------- hero: alterna entre a visão escolhida e o "Progresso por obrigação" ----------
function mostrarVista(i) {
  estado.heroVista = i;
  document.querySelectorAll('.ap-view').forEach((v, k) => { v.classList.toggle('is-on', k === i); v.setAttribute('aria-hidden', String(k !== i)); });
  document.querySelectorAll('.ap-dots button').forEach((b, k) => b.setAttribute('aria-current', String(k === i)));
}
function reiniciarGiro() {
  clearInterval(estado.timer);
  if (window.matchMedia('(prefers-reduced-motion: reduce)').matches) return;
  estado.timer = setInterval(() => mostrarVista((estado.heroVista + 1) % estado.nViews), TROCA_DO_HERO_MS);
}
function instalarHero() {
  const hero = $('apHero');
  document.querySelectorAll('.ap-dots button').forEach((b, k) => b.addEventListener('click', () => { mostrarVista(k); reiniciarGiro(); }));
  hero.addEventListener('mouseenter', () => clearInterval(estado.timer));
  hero.addEventListener('mouseleave', reiniciarGiro);
  hero.addEventListener('focusin', () => clearInterval(estado.timer));
  hero.addEventListener('focusout', reiniciarGiro);
  mostrarVista(0); reiniciarGiro();
}

// Gestor geral: o 2º quadro vira "Progresso por analista" e entra um 3º, "Obrigações por analista".
function prepararGestor(ctx) {
  estado.gestor = ctx;
  estado.nViews = 3;
  const hero = $('apHero');
  const prog = hero.querySelector('.ap-view:nth-child(2) .ap-prog h3');
  if (prog) prog.textContent = 'Progresso por analista';
  hero.querySelector('.ap-views').insertAdjacentHTML('beforeend',
    '<div class="ap-view" aria-hidden="true"><div class="ap-prog"><h3>Obrigações por analista</h3>' +
    '<div class="ap-mx-wrap"><table class="ap-mx" id="apMatriz"></table></div><p class="ap-prog-mais" id="apMxMais"></p></div></div>');
  const dots = hero.querySelector('.ap-dots');
  dots.children[1]?.setAttribute('aria-label', 'Progresso por analista');
  dots.insertAdjacentHTML('beforeend', '<button type="button" aria-label="Obrigações por analista" aria-current="false"></button>');
}

export async function carregarPainelAmPro(supabase) {
  if (!$('apHero') || estado.ligado) return;
  estado.ligado = true;
  estado.supabase = supabase;
  try {
    const { data: { session } } = await supabase.auth.getSession();
    if (session?.user?.id) estado.chave = `tm.ap.escolhas.${session.user.id}`;
  } catch { /* usa a chave genérica */ }
  try {
    const ctx = await contextoEquipe(supabase);
    if (ctx?.gestorGeral) prepararGestor(ctx);
  } catch (e) { console.warn('AM PRO painel: equipe do usuário indisponível', e?.message || e); }
  lerEscolhas();
  instalarMenus();
  instalarHero();
  $('apCiclo').addEventListener('change', () => { estado.escolhaManual = true; estado.mesDaEscolha = mesAtual(); atualizar(); });
  await atualizar();
  const refreshControl = instalarAtualizacaoAmpro(supabase, { cycle: () => $('apCiclo').value || mesAtual(), currentCycle: mesAtual, onUpdated: atualizar });
  $('apCiclo').addEventListener('change', () => { void refreshControl?.request($('apCiclo').value); });
  // Releitura de hora em hora (desempenho atual) e, na virada do mês, troca a competência na hora.
  const devida = () => estado.mesLido !== mesAtual() || Date.now() - (estado.ultimaLeitura || 0) >= ATUALIZA_A_CADA_MS;
  setInterval(() => { if (devida()) atualizar(); }, CONFERE_A_CADA_MS);
  document.addEventListener('visibilitychange', () => { if (!document.hidden && devida()) atualizar(); });
}
