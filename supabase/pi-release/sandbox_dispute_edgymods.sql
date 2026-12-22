-- SANDBOX ONLY (jorrsiirfvvdovabdubh). Run after 20261222003000. Adds one dispute row; changes nothing else.
insert into pi_competitor_disputes (competitor_product_id, correction_evidence_id, historical_evidence_id, original_source_id, reason, detail)
select p.id, n.id, p.evidence_id, p.source_id, 'price_other_product',
       'The page is a lift kit and the $209.99 belongs to another product. Lowering-link classification withdrawn.'
  from pi_competitor_products p
  join pi_evidence n on n.id = 'fb684d16-b678-466a-921c-4939689fbf96' and n.extracted->>'correction_of' = p.id::text
 where p.id = '8cd5452a-2ed5-42ad-af6d-6cf081773b9a' and p.component = 'unknown' and p.price is null
   and p.evidence_id = '915f803b-86fb-4087-a8ea-9e722aa29b41'
on conflict do nothing;
