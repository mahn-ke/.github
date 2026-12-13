import assert from 'node:assert/strict';
import { test } from 'node:test';
import { mergePlans } from './merge-plans.mjs';
import { createReport } from './plan-report.mjs';

const context = { root: 'infrastructure', exitcode: 2, headSha: 'a'.repeat(40), baseSha: 'b'.repeat(40), runId: '1', runAttempt: '1' };
const plan = (address, actions, output) => ({
  format_version: '1.2', terraform_version: '1.15.8',
  configuration: { root_module: { resources: [{ address: 'terraform_data.x', mode: 'managed', type: 'terraform_data', name: 'x' }] } },
  resource_changes: [{ address, mode: 'managed', type: 'terraform_data', name: 'x', provider_name: 'terraform.io/builtin/terraform', change: { actions, before: null, after: { input: 'secret' } } }],
  output_changes: output ? { out: { actions: ['update'], before: 'a', after: 'b' } } : {},
});

test('merges the resource and output changes of every workspace', () => {
  const a = createReport(plan('terraform_data.x["a"]', ['create'], true), context).sanitized;
  const b = createReport(plan('terraform_data.x["b"]', ['delete']), context).sanitized;
  const merged = mergePlans([a, b]);
  assert.equal(merged.resource_changes.length, 2);
  assert.deepEqual(Object.keys(merged.output_changes), ['output_change_1']);
  assert.deepEqual(merged.configuration, a.configuration);
  assert.ok(!JSON.stringify(merged).includes('secret'));
});

test('the merged plan is valid input for the plan report', () => {
  const merged = mergePlans([
    createReport(plan('terraform_data.x["a"]', ['create']), context).sanitized,
    createReport(plan('terraform_data.x["b"]', ['update']), context).sanitized,
  ]);
  const { report } = createReport(merged, context);
  assert.equal(report.resources.length, 2);
  assert.deepEqual(report.resources.map(resource => resource.actions), [['create'], ['update']]);
});

test('refuses nothing to merge and mixed formats', () => {
  assert.throws(() => mergePlans([]), /No plans/);
  assert.throws(() => mergePlans([{ format_version: '1.2' }, { format_version: '1.1' }]), /different formats/);
});
