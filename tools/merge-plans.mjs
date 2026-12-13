// Merges sanitized plans (plan-report.mjs) of several Terraform workspaces of one root into one,
// so infrastructure-terraform-plan publishes a single image: node merge-plans.mjs <output> <plan.json...>
import { readFileSync, writeFileSync } from 'node:fs';
import { resolve } from 'node:path';
import { pathToFileURL } from 'node:url';

export function mergePlans(plans) {
  if (!plans.length) throw new Error('No plans to merge');
  const [first] = plans;
  if (plans.some(plan => plan.format_version !== first.format_version)) throw new Error('Plans use different formats');
  return {
    format_version: first.format_version,
    terraform_version: first.terraform_version,
    // Every workspace plans the same configuration
    configuration: first.configuration,
    resource_changes: plans.flatMap(plan => plan.resource_changes || []),
    output_changes: Object.fromEntries(plans.flatMap(plan => Object.values(plan.output_changes || {}))
      .map((change, index) => [`output_change_${index + 1}`, change])),
  };
}

if (process.argv[1] && import.meta.url === pathToFileURL(resolve(process.argv[1])).href) {
  const [output, ...inputs] = process.argv.slice(2);
  writeFileSync(output, JSON.stringify(mergePlans(inputs.map(input => JSON.parse(readFileSync(input, 'utf8'))))));
}
