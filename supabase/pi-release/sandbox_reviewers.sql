-- SANDBOX only, run by the database owner after 20261222005000. Lets the existing administrator approve corrections.
-- Until someone is listed, every approval is refused.
insert into pi_competitor_reviewers (user_id) select id from profiles where role in ('admin', 'super_user') on conflict do nothing;
