-- 10: wording updates (Ground School Zero, fee notes)
update step_templates set
  title = 'Read – Ground School Zero (the ground school before ground school)',
  help  = 'Mandatory for every SAC aspiring pilot. Before you chase a licence, learn how the journey really works: regulations, training pathways, costs and core flight topics, in 10 short modules. Free, and it puts you ahead of every other applicant. [Open Ground School Zero](https://sudishaviation.com.np/pre-flight-academy/)'
where key = 'preflight_academy';

update step_templates set
  title = 'SAC service fee – NPR 20,000 (payable only after your visa is issued)',
  help  = 'Nothing to pay now. This is due only if your visa is approved. If you reapply it stays on hold, and if your visa is not granted you never pay it. Once approved, pay by bank transfer, then enter the date and bank reference; SAC confirms once received.'
where key = 'sac_fee_2';

update step_templates set
  help = 'Pay by bank transfer, then enter the date and bank reference. SAC confirms once received. This fee is non-refundable.'
where key = 'sac_fee_1';

update step_templates set
  help = 'Paid directly to the US government. If your visa is refused and you reapply, you normally do not pay again: the SEVIS fee can be reused for a new application made within 12 months of payment. Confirm with SAC before paying anything twice.'
where key = 'sevis_fee';

update fees set note = 'Due only after your visa is issued. Never payable if your visa is not granted.' where key = 'sac_fee_2';
update fees set note = 'Paid directly on the US government website. Reusable if you reapply within 12 months of payment (confirm with SAC).' where key = 'sevis';
