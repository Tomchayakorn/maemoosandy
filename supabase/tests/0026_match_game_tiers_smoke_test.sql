-- Smoke test for migration 0026 (จับคู่ภาพเหมือน reward ladder up to 500). Run it in the Supabase SQL editor AFTER running 0026.
--
-- ONE DO block = one transaction that always ends with an exception on purpose, so EVERYTHING is rolled back (no coins, ledger rows or rounds kept).
--   * success -> the editor shows an "error" whose text starts with  ALL PASSED  followed by the PASS lines (this is the expected result)
--   * failure -> the error text starts with  FAIL:  and says which check broke
-- Needs at least one signed-up user (a wallet row). Test layout: cards 0+1, 2+3, 4+5, 6+7, 8+9, 10+11 are the pairs; cards 0 and 2 differ.

do $$
declare
  uid   uuid;
  r     jsonb;
  rid   uuid;
  lay   integer[] := array[0,0,1,1,2,2,3,3,4,4,5,5];
  want  integer[] := array[500,150,80,45,40,35,30]; -- by turns 6..12
  t     integer;
  i     integer;
  s     integer;
  before integer;
  n     integer;
  msgs  text := '';
begin
  select user_id into uid from public.wallets order by created_at limit 1;
  if uid is null then raise exception 'FAIL: no wallet found - sign up one user first'; end if;
  delete from public.match_game_rounds where user_id = uid; -- inside the transaction only
  update public.wallets set balance = 5000 where user_id = uid;

  -- 1. the ladder and the unchanged constants ------------------------------------------------------------
  for t in 6..12 loop
    if public.match_tier_total(t) <> want[t - 5] then raise exception 'FAIL: ladder at % turns', t; end if;
  end loop;
  if public.match_tier_total(5) is not null or public.match_tier_total(13) is not null then raise exception 'FAIL: ladder range'; end if;
  if public.match_cost() <> 20 or public.match_max_turns() <> 12 or public.match_pair_reward() <> 5 or public.match_daily_rounds() <> 3
     or public.match_clear_bonus() <> 15 then raise exception 'FAIL: constants'; end if;
  msgs := msgs || E'\nPASS 1: ladder 500/150/80/45/40/35/30; cost 20, 12 turns, 3 rounds a day unchanged';

  -- 2. clear the board in every number of turns (t - 6 misses first), each paid exactly once --------------------
  for t in 6..12 loop
    update public.match_game_rounds set play_date = play_date - 1 where user_id = uid; -- frees the daily limit, inside the test only
    select balance into before from public.wallets where user_id = uid;
    r := public.match_start_v2(uid, lay);
    rid := (r ->> 'round_id')::uuid;
    if (r ->> 'rules_version')::int <> 2 or r ->> 'layout' is not null or (r ->> 'balance')::int <> before - 20 then raise exception 'FAIL: start (%)', r; end if;
    s := 0;
    for i in 1..(t - 6) loop
      r := public.match_flip(uid, rid, 0, s); r := public.match_flip(uid, rid, 2, s + 1); s := s + 2;
    end loop;
    for i in 0..5 loop
      r := public.match_flip(uid, rid, i * 2, s); r := public.match_flip(uid, rid, i * 2 + 1, s + 1); s := s + 2;
    end loop;
    if r ->> 'status' <> 'finished' or (r ->> 'turns_used')::int <> t or (r ->> 'payout')::int <> want[t - 5]
       or (r ->> 'balance')::int <> before - 20 + want[t - 5] or (r -> 'flip' ->> 'bonus')::int <> want[t - 5] - 30 then
      raise exception 'FAIL: clear in % turns (%)', t, r; end if;
    if (select count(*) from public.wallet_ledger where ref_id = rid and reason = 'match_win' and coins_delta = 5) <> 6
       or (select coalesce(sum(coins_delta), 0) from public.wallet_ledger where ref_id = rid and reason = 'match_bonus') <> want[t - 5] - 30
       or (select count(*) from public.wallet_ledger where ref_id = rid and reason = 'match_bonus') <> (case when t = 12 then 0 else 1 end) then
      raise exception 'FAIL: ledger rows at % turns', t; end if;
    begin perform public.match_flip(uid, rid, 0, s); raise exception 'FAIL: flip on a finished round';
    exception when others then if sqlerrm not like '%ROUND_NOT_ACTIVE%' then raise; end if; end;
  end loop;
  msgs := msgs || E'\nPASS 2: every number of turns pays its step once (500 down to 30), ledger rows match';

  -- 3. turns run out: 5 per pair, no bonus ------------------------------------------------------------------------
  update public.match_game_rounds set play_date = play_date - 1 where user_id = uid;
  select balance into before from public.wallets where user_id = uid;
  r := public.match_start_v2(uid, lay);
  rid := (r ->> 'round_id')::uuid;
  for i in 0..6 loop r := public.match_flip(uid, rid, 0, i * 2); r := public.match_flip(uid, rid, 2, i * 2 + 1); end loop;
  for i in 0..4 loop r := public.match_flip(uid, rid, i * 2, 14 + i * 2); r := public.match_flip(uid, rid, i * 2 + 1, 15 + i * 2); end loop;
  if r ->> 'status' <> 'finished' or (r ->> 'pairs')::int <> 5 or (r ->> 'payout')::int <> 25 or (r ->> 'balance')::int <> before - 20 + 25 then
    raise exception 'FAIL: unfinished round (%)', r; end if;
  if exists (select 1 from public.wallet_ledger where ref_id = rid and reason = 'match_bonus') then raise exception 'FAIL: bonus without a full board'; end if;
  msgs := msgs || E'\nPASS 3: an unfinished board keeps 5 per pair (25) and no bonus';

  -- 4. a round of the old rules still pays 45 at most, whatever the turns -------------------------------------------
  update public.match_game_rounds set play_date = play_date - 1 where user_id = uid;
  select balance into before from public.wallets where user_id = uid;
  r := public.match_start(uid, lay);
  rid := (r ->> 'round_id')::uuid;
  for i in 0..5 loop r := public.match_flip(uid, rid, i * 2, i * 2); r := public.match_flip(uid, rid, i * 2 + 1, i * 2 + 1); end loop;
  if (r ->> 'rules_version')::int <> 1 or (r ->> 'payout')::int <> 45 or (r ->> 'balance')::int <> before - 20 + 45 then raise exception 'FAIL: old-rules round (%)', r; end if;
  begin update public.match_game_rounds set payout = 46 where id = rid; raise exception 'FAIL: old round above 45 accepted';
  exception when check_violation then null; end;
  begin update public.match_game_rounds set rules_version = 2, payout = 501 where id = rid; raise exception 'FAIL: payout above 500 accepted';
  exception when check_violation then null; end;
  msgs := msgs || E'\nPASS 4: old-rules rounds pay 45; the table refuses anything above 45 / 500';

  -- 5. three rounds a day, both versions counted; one active round -------------------------------------------------
  update public.match_game_rounds set play_date = play_date - 1 where user_id = uid;
  r := public.match_start_v2(uid, lay); rid := (r ->> 'round_id')::uuid;
  begin perform public.match_start_v2(uid, lay); raise exception 'FAIL: second active round';
  exception when others then if sqlerrm not like '%ACTIVE_ROUND_EXISTS%' then raise; end if; end;
  for i in 0..11 loop r := public.match_flip(uid, rid, 0, i * 2); r := public.match_flip(uid, rid, 2, i * 2 + 1); end loop;
  r := public.match_start(uid, lay); rid := (r ->> 'round_id')::uuid;
  for i in 0..11 loop r := public.match_flip(uid, rid, 0, i * 2); r := public.match_flip(uid, rid, 2, i * 2 + 1); end loop;
  r := public.match_start_v2(uid, lay); rid := (r ->> 'round_id')::uuid;
  for i in 0..11 loop r := public.match_flip(uid, rid, 0, i * 2); r := public.match_flip(uid, rid, 2, i * 2 + 1); end loop;
  begin perform public.match_start_v2(uid, lay); raise exception 'FAIL: a fourth round today';
  exception when others then if sqlerrm not like '%DAILY_LIMIT_REACHED%' then raise; end if; end;
  msgs := msgs || E'\nPASS 5: three rounds a day across both versions, one active round';

  -- 6. conservation: wallet balance = 5000 + every ledger row of these rounds -----------------------------------------
  select 5000 + coalesce(sum(coins_delta), 0) into n from public.wallet_ledger
   where user_id = uid and reason in ('match_bet', 'match_win', 'match_bonus') and ref_id in (select id from public.match_game_rounds where user_id = uid);
  if n <> (select balance from public.wallets where user_id = uid) then raise exception 'FAIL: ledger does not add up to the balance'; end if;
  msgs := msgs || E'\nPASS 6: wallet_ledger = wallets.balance';

  raise exception '%', 'ALL PASSED (rolled back)' || msgs;
end;
$$;
