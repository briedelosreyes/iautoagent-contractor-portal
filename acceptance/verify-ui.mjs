import assert from 'node:assert/strict';
import fs from 'node:fs/promises';
import vm from 'node:vm';

export async function verifyUI(path) {
  const html=await fs.readFile(path,'utf8');
  for(const script of html.matchAll(/<script(?:\s[^>]*)?>([\s\S]*?)<\/script>/g))new vm.Script(script[1]);
  const checks=[];
  const check=(name,fn)=>{fn();checks.push(name);};
  const card=(name,status)=>({dataset:{search:name.toLowerCase(),paymentStatus:status},hidden:false,detail:{open:false}});
  const run=(id,cards)=>({dataset:{payrollRunId:id},cards,search:{value:''},payment:{value:'all'},empty:{hidden:true,classList:{toggle(_,hidden){this.owner.hidden=hidden;}}},
    querySelector(selector){return selector==='[data-payroll-search]'?this.search:selector==='[data-payroll-payment-filter]'?this.payment:this.empty;},
    querySelectorAll(selector){if(selector==='[data-payroll-contractor]')return this.cards;if(selector.includes('details'))return this.cards.filter(c=>!selector.includes(':not')||!c.hidden).map(c=>c.detail);throw new Error(selector);}});
  const a=run('a',[card('Todd','paid'),card('Steve','projected')]);
  const b=run('b',[card('Jay','paid')]);
  a.empty.classList.owner=a.empty;b.empty.classList.owner=b.empty;
  const handlers={};
  const ctx={state:{payrollFiltersByRun:{}},E:{portalContent:{querySelectorAll:()=>[a,b],addEventListener:(type,fn)=>handlers[type]=fn}},console};
  const filterCode=html.slice(html.indexOf('    function applyPayrollContractorFilter('),html.indexOf('    function renderPayments(){'));
  vm.runInNewContext(filterCode,ctx);
  a.payment.value='unpaid';ctx.applyPayrollContractorFilter(a);
  check('Unpaid filter affects only its payroll run',()=>{assert(a.cards[0].hidden);assert(!a.cards[1].hidden);assert(!b.cards[0].hidden);});
  a.search.value='Todd';ctx.applyPayrollContractorFilter(a);
  check('Empty state belongs to the filtered run',()=>{assert(!a.empty.hidden);assert(b.empty.hidden);});
  a.payment.value='all';ctx.applyPayrollContractorFilter(a);
  check('Search matches paid contractor without affecting other runs',()=>{assert(!a.cards[0].hidden);assert(a.cards[1].hidden);assert(!b.cards[0].hidden);});
  b.search.value='Jay';ctx.applyPayrollContractorFilter(b);
  check('Filter state persists separately for each run',()=>{assert.equal(ctx.state.payrollFiltersByRun.a.search,'Todd');assert.equal(ctx.state.payrollFiltersByRun.b.search,'Jay');});
  const clickCode=html.split('\n').find(line=>line.trim().startsWith('E.portalContent.addEventListener("click"'));
  vm.runInNewContext(clickCode,ctx);
  const click=async action=>handlers.click({target:{closest:()=>({dataset:{action},closest:()=>a})}});
  await click('expand-payroll');
  check('Expand All opens visible details only within its run',()=>{assert(a.cards[0].detail.open);assert(!a.cards[1].detail.open);assert(!b.cards[0].detail.open);});
  b.cards[0].detail.open=true;await click('collapse-payroll');
  check('Collapse All leaves another payroll run unchanged',()=>{assert(!a.cards[0].detail.open);assert(b.cards[0].detail.open);});
  check('Retired Payroll Team role cannot be assigned',()=>assert(!html.includes('data-user-role="payroll_team"')));
  check('Director of Operations title keeps the existing manager permission code',()=>assert(html.includes('client_services_director: "Director of Operations"')));
  check('Unsupported draft-cancellation button is disabled in rendering',()=>assert(html.includes('const showCancelAction=false;')));
  return {passed:checks.length,checks};
}
