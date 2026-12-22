-- SANDBOX ONLY (jorrsiirfvvdovabdubh). Run after 20261222004000. Adds one row; changes no existing record.
insert into pi_competitor_fit_locks (competitor_product_id, correction_evidence_id, max_applicability)
select p.id, n.id, 'family_only'
  from pi_competitor_products p
  join pi_evidence n on n.id = '0b2a3c3d-6f32-4e81-9a5f-0a72c105c5b8' and n.extracted->>'correction_of' = p.id::text
 where p.id = '27f1822c-4b9a-4196-ba84-1c0289f17a97' and p.applicability = 'family_only'
on conflict do nothing;
