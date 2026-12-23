-- Define the auction RPC contracts and refresh PostgREST without resetting auction data.

alter table public.kpl_auction_state
  add column if not exists current_round integer not null default 1,
  add column if not exists round_had_sale boolean not null default false;

alter table public.kpl_players
  add column if not exists last_auction_round integer not null default 0,
  add column if not exists auction_round_position integer;

create or replace function public.kpl_player_has_duplicate_sale(p_player_id uuid)
returns boolean
language sql
stable
security definer
set search_path = ''
as $function$
  select exists (
    select 1
    from public.kpl_players player
    join public.kpl_players sold
      on sold.id <> player.id
      and sold.status = 'sold'
      and lower(btrim(sold.player_name)) = lower(btrim(player.player_name))
    where player.id = p_player_id
      and btrim(player.player_name) <> ''
  );
$function$;

create or replace function public.kpl_recover_current_player()
returns uuid
language plpgsql
security definer
set search_path = ''
as $function$
declare
  v_state public.kpl_auction_state%rowtype;
  v_player_id uuid;
begin
  if not exists (
    select 1 from public.kpl_admins where user_id = (select auth.uid())
  ) then
    raise exception 'Only an approved KPL admin can recover the current player'
      using errcode = '42501';
  end if;

  select * into v_state
  from public.kpl_auction_state
  where id = true
  for update;
  if not found then raise exception 'Auction state not found'; end if;

  if v_state.current_player_id is not null and exists (
    select 1
    from public.kpl_players player
    where player.id = v_state.current_player_id
      and player.status = 'live'
      and player.sold_team_id is null
      and player.sold_price is null
      and not public.kpl_player_has_duplicate_sale(player.id)
  ) then
    return v_state.current_player_id;
  end if;

  select player.id into v_player_id
  from public.kpl_players player
  where player.status = 'live'
    and player.sold_team_id is null
    and player.sold_price is null
    and not public.kpl_player_has_duplicate_sale(player.id)
  order by player.updated_at desc nulls last, player.id
  limit 1
  for update skip locked;

  if v_player_id is not null then
    update public.kpl_auction_state
    set current_player_id = v_player_id,
        updated_at = clock_timestamp()
    where id = true;
    return v_player_id;
  end if;

  return public.kpl_advance_auction_queue();
end;
$function$;

create or replace function public.kpl_prepare_auction_round(p_round integer)
returns void
language sql
security definer
set search_path = ''
as $function$
  with shuffled as (
    select player.id, row_number() over (order by random())::integer as position
    from public.kpl_players player
    where player.status in ('pending', 'unsold')
      and (p_round > 1 or player.status = 'pending')
      and player.last_auction_round < p_round
      and player.sold_team_id is null
      and player.sold_price is null
      and not public.kpl_player_has_duplicate_sale(player.id)
  )
  update public.kpl_players player
  set auction_round_position = shuffled.position
  from shuffled
  where player.id = shuffled.id;
$function$;

create or replace function public.kpl_next_auction_player_id(p_round integer)
returns uuid
language plpgsql
security definer
set search_path = ''
as $function$
declare
  v_player_id uuid;
begin
  select player.id into v_player_id
  from public.kpl_players player
  where player.status in ('pending', 'unsold')
    and (p_round > 1 or player.status = 'pending')
    and player.last_auction_round < p_round
    and player.sold_team_id is null
    and player.sold_price is null
    and not public.kpl_player_has_duplicate_sale(player.id)
  order by player.auction_round_position nulls last,
    player.created_at nulls first,
    player.player_number,
    player.id
  limit 1
  for update skip locked;

  return v_player_id;
end;
$function$;

create or replace function public.kpl_advance_auction_queue()
returns uuid
language plpgsql
security definer
set search_path = ''
as $function$
declare
  v_state public.kpl_auction_state%rowtype;
  v_next_player_id uuid;
  v_next_round integer;
  v_has_remaining boolean;
  v_now timestamptz := clock_timestamp();
begin
  select * into v_state
  from public.kpl_auction_state
  where id = true
  for update;
  if not found then raise exception 'Auction state not found'; end if;

  v_next_player_id := public.kpl_next_auction_player_id(v_state.current_round);
  if v_next_player_id is not null then
    update public.kpl_players
    set status = 'live', updated_at = v_now
    where id = v_next_player_id;
    update public.kpl_auction_state
    set current_player_id = v_next_player_id, updated_at = v_now
    where id = true;
    return v_next_player_id;
  end if;

  select exists (
    select 1
    from public.kpl_players player
    where player.status in ('pending', 'unsold')
      and player.sold_team_id is null
      and player.sold_price is null
      and not public.kpl_player_has_duplicate_sale(player.id)
  ) into v_has_remaining;

  if not v_has_remaining then
    update public.kpl_auction_state
    set is_live = false, current_player_id = null, updated_at = v_now
    where id = true;
    return null;
  end if;

  v_next_round := v_state.current_round + 1;
  perform public.kpl_prepare_auction_round(v_next_round);
  v_next_player_id := public.kpl_next_auction_player_id(v_next_round);
  if v_next_player_id is null then
    update public.kpl_auction_state
    set current_round = v_next_round,
        round_had_sale = false,
        is_live = false,
        current_player_id = null,
        updated_at = v_now
    where id = true;
    return null;
  end if;

  update public.kpl_players
  set status = 'live', updated_at = v_now
  where id = v_next_player_id;
  update public.kpl_auction_state
  set current_round = v_next_round,
      round_had_sale = false,
      current_player_id = v_next_player_id,
      updated_at = v_now
  where id = true;
  return v_next_player_id;
end;
$function$;

create or replace function public.kpl_toggle_auction_live()
returns boolean
language plpgsql
security definer
set search_path = ''
as $function$
declare
  v_state public.kpl_auction_state%rowtype;
  v_player_id uuid;
  v_player public.kpl_players%rowtype;
  v_next_round integer;
  v_now timestamptz := clock_timestamp();
begin
  if not exists (
    select 1 from public.kpl_admins where user_id = (select auth.uid())
  ) then
    raise exception 'Only an approved KPL admin can control the auction'
      using errcode = '42501';
  end if;

  select * into v_state
  from public.kpl_auction_state
  where id = true
  for update;
  if not found then raise exception 'Auction state not found'; end if;

  if v_state.is_live then
    update public.kpl_auction_state
    set is_live = false, updated_at = v_now
    where id = true;
    return false;
  end if;

  if v_state.current_player_id is not null then
    select * into v_player
    from public.kpl_players
    where id = v_state.current_player_id
    for update;
    if found and v_player.status = 'live'
      and v_player.sold_team_id is null
      and v_player.sold_price is null
      and not public.kpl_player_has_duplicate_sale(v_player.id) then
      v_player_id := v_player.id;
    end if;
  end if;

  if v_player_id is null then
    select player.id into v_player_id
    from public.kpl_players player
    where player.status = 'live'
      and player.sold_team_id is null
      and player.sold_price is null
      and not public.kpl_player_has_duplicate_sale(player.id)
    order by player.updated_at desc nulls last, player.id
    limit 1
    for update skip locked;
  end if;

  if v_player_id is null then
    v_player_id := public.kpl_next_auction_player_id(v_state.current_round);
    if v_player_id is null then
      if not exists (
        select 1
        from public.kpl_players player
        where player.status in ('pending', 'unsold')
          and player.sold_team_id is null
          and player.sold_price is null
          and not public.kpl_player_has_duplicate_sale(player.id)
      ) then
        raise exception 'No unresolved players are available to auction';
      end if;

      v_next_round := v_state.current_round + 1;
      perform public.kpl_prepare_auction_round(v_next_round);
      v_player_id := public.kpl_next_auction_player_id(v_next_round);
      if v_player_id is null then
        raise exception 'No eligible players are available in the next re-auction round';
      end if;
      v_state.current_round := v_next_round;
      v_state.round_had_sale := false;
    end if;

    update public.kpl_players
    set status = 'live', updated_at = v_now
    where id = v_player_id;
  end if;

  update public.kpl_auction_state
  set is_live = true,
      current_round = v_state.current_round,
      round_had_sale = v_state.round_had_sale,
      current_player_id = v_player_id,
      updated_at = v_now
  where id = true;
  return true;
end;
$function$;

create or replace function public.kpl_pick_next_auction_player()
returns uuid
language plpgsql
security definer
set search_path = ''
as $function$
declare
  v_state public.kpl_auction_state%rowtype;
  v_player_id uuid;
  v_now timestamptz := clock_timestamp();
begin
  if not exists (
    select 1 from public.kpl_admins where user_id = (select auth.uid())
  ) then
    raise exception 'Only an approved KPL admin can select players'
      using errcode = '42501';
  end if;

  select * into v_state
  from public.kpl_auction_state
  where id = true
  for update;
  if not found then raise exception 'Auction state not found'; end if;

  if v_state.current_player_id is not null and exists (
    select 1
    from public.kpl_players player
    where player.id = v_state.current_player_id
      and player.status = 'live'
      and player.sold_team_id is null
      and player.sold_price is null
      and not public.kpl_player_has_duplicate_sale(player.id)
  ) then
    return v_state.current_player_id;
  end if;

  select player.id into v_player_id
  from public.kpl_players player
  where player.status = 'live'
    and player.sold_team_id is null
    and player.sold_price is null
    and not public.kpl_player_has_duplicate_sale(player.id)
  order by player.updated_at desc nulls last, player.id
  limit 1
  for update skip locked;

  if v_player_id is null then
    v_player_id := public.kpl_next_auction_player_id(v_state.current_round);
    if v_player_id is not null then
      update public.kpl_players
      set status = 'live', updated_at = v_now
      where id = v_player_id;
    end if;
  end if;

  update public.kpl_auction_state
  set current_player_id = v_player_id, updated_at = v_now
  where id = true;
  return v_player_id;
end;
$function$;

create or replace function public.kpl_select_current_player(p_player_id uuid)
returns void
language plpgsql
security definer
set search_path = ''
as $function$
declare
  v_state public.kpl_auction_state%rowtype;
  v_player public.kpl_players%rowtype;
  v_previous public.kpl_players%rowtype;
  v_now timestamptz := clock_timestamp();
begin
  if not exists (
    select 1 from public.kpl_admins where user_id = (select auth.uid())
  ) then
    raise exception 'Only an approved KPL admin can select players'
      using errcode = '42501';
  end if;

  select * into v_state
  from public.kpl_auction_state
  where id = true
  for update;
  if not found then raise exception 'Auction state not found'; end if;

  select * into v_player
  from public.kpl_players
  where id = p_player_id
  for update;
  if not found then raise exception 'Player not found'; end if;

  if v_player.status = 'sold'
    or v_player.sold_team_id is not null
    or v_player.sold_price is not null
    or public.kpl_player_has_duplicate_sale(p_player_id) then
    raise exception 'A player with a confirmed sale cannot be selected';
  end if;

  if v_player.status = 'live' and v_state.current_player_id = p_player_id then
    return;
  end if;
  if v_player.status not in ('pending', 'unsold')
    or v_player.last_auction_round >= v_state.current_round
    or (v_state.current_round = 1 and v_player.status = 'unsold') then
    raise exception 'Choose a player eligible in the current auction round';
  end if;

  if v_state.current_player_id is not null
    and v_state.current_player_id <> p_player_id then
    select * into v_previous
    from public.kpl_players
    where id = v_state.current_player_id
    for update;
    if found and v_previous.status = 'live'
      and v_previous.sold_team_id is null
      and v_previous.sold_price is null then
      if exists (
        select 1
        from public.kpl_bids bid
        where bid.player_id = v_previous.id
          and (v_previous.updated_at is null or bid.created_at >= v_previous.updated_at)
      ) then
        raise exception 'The current player has bids; finalize or resolve that player before changing selection';
      end if;
      update public.kpl_players
      set status = 'pending',
          last_auction_round = v_state.current_round,
          updated_at = v_now
      where id = v_previous.id;
    end if;
  end if;

  update public.kpl_players
  set status = 'live', updated_at = v_now
  where id = p_player_id
    and status in ('pending', 'unsold')
    and last_auction_round < v_state.current_round
    and (v_state.current_round > 1 or status = 'pending')
    and sold_team_id is null
    and sold_price is null;
  if not found then
    raise exception 'Player changed before selection completed; refresh and retry';
  end if;

  update public.kpl_auction_state
  set current_player_id = p_player_id, updated_at = v_now
  where id = true;
end;
$function$;

create or replace function public.kpl_skip_current_player(p_player_id uuid)
returns uuid
language plpgsql
security definer
set search_path = ''
as $function$
declare
  v_state public.kpl_auction_state%rowtype;
  v_player public.kpl_players%rowtype;
begin
  if not exists (
    select 1 from public.kpl_admins where user_id = (select auth.uid())
  ) then
    raise exception 'Only an approved KPL admin can skip players'
      using errcode = '42501';
  end if;

  select * into v_state
  from public.kpl_auction_state
  where id = true
  for update;
  if not found or not v_state.is_live
    or v_state.current_player_id is distinct from p_player_id then
    raise exception 'Player is no longer the current live auction player';
  end if;

  select * into v_player
  from public.kpl_players
  where id = p_player_id
  for update;
  if not found or v_player.status <> 'live'
    or v_player.sold_team_id is not null
    or v_player.sold_price is not null
    or public.kpl_player_has_duplicate_sale(p_player_id) then
    raise exception 'Player is not eligible to be skipped';
  end if;
  if exists (
    select 1
    from public.kpl_bids bid
    where bid.player_id = p_player_id
      and (v_player.updated_at is null or bid.created_at >= v_player.updated_at)
  ) then
    raise exception 'This player has bids in the current round and cannot be skipped';
  end if;

  update public.kpl_players
  set status = 'pending',
      last_auction_round = v_state.current_round,
      updated_at = clock_timestamp()
  where id = p_player_id;

  return public.kpl_advance_auction_queue();
end;
$function$;

create or replace function public.kpl_mark_unsold_and_advance(p_player_id uuid)
returns uuid
language plpgsql
security definer
set search_path = ''
as $function$
declare
  v_state public.kpl_auction_state%rowtype;
  v_player public.kpl_players%rowtype;
begin
  if not exists (
    select 1 from public.kpl_admins where user_id = (select auth.uid())
  ) then
    raise exception 'Only an approved KPL admin can mark players unsold'
      using errcode = '42501';
  end if;

  select * into v_state
  from public.kpl_auction_state
  where id = true
  for update;
  if not found or not v_state.is_live
    or v_state.current_player_id is distinct from p_player_id then
    raise exception 'Player is no longer the current live auction player';
  end if;

  select * into v_player
  from public.kpl_players
  where id = p_player_id
  for update;
  if not found or v_player.status <> 'live'
    or v_player.sold_team_id is not null
    or v_player.sold_price is not null
    or public.kpl_player_has_duplicate_sale(p_player_id) then
    raise exception 'Player is not eligible to be marked unsold';
  end if;
  if exists (
    select 1
    from public.kpl_bids bid
    where bid.player_id = p_player_id
      and (v_player.updated_at is null or bid.created_at >= v_player.updated_at)
  ) then
    raise exception 'This player has received bids in the current round';
  end if;

  update public.kpl_players
  set status = 'unsold',
      sold_team_id = null,
      sold_price = null,
      last_auction_round = v_state.current_round,
      updated_at = clock_timestamp()
  where id = p_player_id;

  return public.kpl_advance_auction_queue();
end;
$function$;

create or replace function public.kpl_start_next_auction_round()
returns uuid
language plpgsql
security definer
set search_path = ''
as $function$
declare
  v_state public.kpl_auction_state%rowtype;
  v_next_round integer;
  v_next_player_id uuid;
  v_now timestamptz := clock_timestamp();
begin
  if not exists (
    select 1 from public.kpl_admins where user_id = (select auth.uid())
  ) then
    raise exception 'Only an approved KPL admin can start a new auction round'
      using errcode = '42501';
  end if;

  select * into v_state
  from public.kpl_auction_state
  where id = true
  for update;
  if not found then raise exception 'Auction state not found'; end if;
  if v_state.is_live or v_state.current_player_id is not null then
    raise exception 'Pause and clear the current player before starting another round';
  end if;
  if exists (
    select 1
    from public.kpl_players player
    where player.status in ('pending', 'unsold')
      and player.last_auction_round < v_state.current_round
      and (v_state.current_round > 1 or player.status = 'pending')
      and player.sold_team_id is null
      and player.sold_price is null
      and not public.kpl_player_has_duplicate_sale(player.id)
  ) then
    raise exception 'The current round still has eligible players';
  end if;

  v_next_round := v_state.current_round + 1;
  perform public.kpl_prepare_auction_round(v_next_round);
  v_next_player_id := public.kpl_next_auction_player_id(v_next_round);
  if v_next_player_id is null then
    raise exception 'No unresolved players are available for another auction round';
  end if;

  update public.kpl_players
  set status = 'live', updated_at = v_now
  where id = v_next_player_id;
  update public.kpl_auction_state
  set current_round = v_next_round,
      round_had_sale = false,
      is_live = true,
      current_player_id = v_next_player_id,
      updated_at = v_now
  where id = true;
  return v_next_player_id;
end;
$function$;

create or replace function public.kpl_place_bid(
  p_player_id uuid,
  p_team_id text,
  p_amount integer
)
returns jsonb
language plpgsql
security invoker
set search_path = ''
as $function$
declare
  v_player public.kpl_players%rowtype;
  v_team public.kpl_teams%rowtype;
  v_state public.kpl_auction_state%rowtype;
  v_top_amount bigint;
  v_minimum_amount bigint;
  v_bid public.kpl_bids%rowtype;
begin
  if not exists (
    select 1 from public.kpl_admins where user_id = (select auth.uid())
  ) then
    raise exception 'Only an approved KPL admin can place bids'
      using errcode = '42501';
  end if;
  if p_amount is null or p_amount <= 0 then
    raise exception 'Bid amount must be positive';
  end if;

  select * into v_state
  from public.kpl_auction_state
  where id = true
  for update;
  if not found or not v_state.is_live then
    raise exception 'Auction is not live';
  end if;
  if v_state.current_player_id is distinct from p_player_id then
    raise exception 'This player is no longer current';
  end if;

  select * into v_player
  from public.kpl_players
  where id = p_player_id
  for update;
  if not found or v_player.status <> 'live' then
    raise exception 'Player is not live for bidding';
  end if;
  if v_player.sold_team_id is not null or v_player.sold_price is not null then
    raise exception 'A player with a confirmed sale cannot receive bids';
  end if;

  select * into v_team
  from public.kpl_teams
  where id = p_team_id
  for update;
  if not found then raise exception 'Team not found'; end if;

  select bid.amount into v_top_amount
  from public.kpl_bids bid
  where bid.player_id = p_player_id
    and (v_player.updated_at is null or bid.created_at >= v_player.updated_at)
  order by bid.amount desc, bid.created_at desc, bid.id desc
  limit 1;
  if not found then v_top_amount := coalesce(v_player.base_price, 0); end if;
  v_minimum_amount := v_top_amount + 100;
  if p_amount < v_minimum_amount then
    raise exception 'Bid must be at least % (100 above the current highest bid)',
      v_minimum_amount;
  end if;
  if exists (
    select 1
    from public.kpl_bids bid
    where bid.player_id = p_player_id
      and bid.team_id = p_team_id
      and bid.amount = p_amount
  ) then
    raise exception 'Duplicate bid rejected';
  end if;
  if p_amount > v_team.budget_remaining then
    raise exception 'Bid exceeds team purse';
  end if;

  insert into public.kpl_bids(player_id, team_id, amount, created_by)
  values (p_player_id, p_team_id, p_amount, (select auth.uid()))
  returning * into v_bid;

  return jsonb_build_object(
    'id', v_bid.id,
    'player_id', v_bid.player_id,
    'team_id', v_bid.team_id,
    'amount', v_bid.amount,
    'created_at', v_bid.created_at
  );
end;
$function$;

create or replace function public.kpl_finalize_sale(
  p_player_id uuid,
  p_team_id text,
  p_amount integer
)
returns void
language plpgsql
security definer
set search_path = ''
as $function$
declare
  v_player public.kpl_players%rowtype;
  v_team public.kpl_teams%rowtype;
  v_state public.kpl_auction_state%rowtype;
  v_top_bid public.kpl_bids%rowtype;
begin
  if not exists (
    select 1 from public.kpl_admins where user_id = (select auth.uid())
  ) then
    raise exception 'Only an approved KPL admin can finalize a sale'
      using errcode = '42501';
  end if;

  select * into v_state
  from public.kpl_auction_state
  where id = true
  for update;
  if not found or not v_state.is_live
    or v_state.current_player_id is distinct from p_player_id then
    raise exception 'Player is no longer current';
  end if;

  select * into v_player
  from public.kpl_players
  where id = p_player_id
  for update;
  if not found or v_player.status <> 'live'
    or v_player.sold_team_id is not null or v_player.sold_price is not null
    or public.kpl_player_has_duplicate_sale(p_player_id) then
    raise exception 'Player is not eligible for sale';
  end if;
  if p_amount is null or p_amount <= 0 then
    raise exception 'Sale amount must be positive';
  end if;

  select * into v_top_bid
  from public.kpl_bids bid
  where bid.player_id = p_player_id
    and (v_player.updated_at is null or bid.created_at >= v_player.updated_at)
  order by bid.amount desc, bid.created_at desc, bid.id desc
  limit 1;
  if not found then
    raise exception 'Place a valid bid before confirming SOLD';
  end if;
  if v_top_bid.team_id <> p_team_id or v_top_bid.amount <> p_amount then
    raise exception 'Sale must match the current highest bid and team';
  end if;

  select * into v_team
  from public.kpl_teams
  where id = p_team_id
  for update;
  if not found then raise exception 'Team not found'; end if;
  if v_team.budget_remaining < v_top_bid.amount then
    raise exception 'Insufficient team budget';
  end if;

  update public.kpl_teams
  set budget_remaining = budget_remaining - v_top_bid.amount
  where id = p_team_id;

  update public.kpl_players
  set status = 'sold',
      sold_team_id = p_team_id,
      sold_price = v_top_bid.amount,
      last_auction_round = v_state.current_round,
      updated_at = clock_timestamp()
  where id = p_player_id;

  update public.kpl_auction_state
  set round_had_sale = true,
      updated_at = clock_timestamp()
  where id = true;

  perform public.kpl_advance_auction_queue();
end;
$function$;

revoke all on function public.kpl_player_has_duplicate_sale(uuid) from public, anon, authenticated;
revoke all on function public.kpl_prepare_auction_round(integer) from public, anon, authenticated;
revoke all on function public.kpl_next_auction_player_id(integer) from public, anon, authenticated;
revoke all on function public.kpl_advance_auction_queue() from public, anon, authenticated;

revoke all on function public.kpl_pick_next_auction_player() from public, anon;
revoke all on function public.kpl_recover_current_player() from public, anon;
revoke all on function public.kpl_toggle_auction_live() from public, anon;
revoke all on function public.kpl_select_current_player(uuid) from public, anon;
revoke all on function public.kpl_skip_current_player(uuid) from public, anon;
revoke all on function public.kpl_mark_unsold_and_advance(uuid) from public, anon;
revoke all on function public.kpl_start_next_auction_round() from public, anon;
revoke all on function public.kpl_place_bid(uuid, text, integer) from public, anon;
revoke all on function public.kpl_finalize_sale(uuid, text, integer) from public, anon;

grant execute on function public.kpl_pick_next_auction_player() to authenticated;
grant execute on function public.kpl_recover_current_player() to authenticated;
grant execute on function public.kpl_toggle_auction_live() to authenticated;
grant execute on function public.kpl_select_current_player(uuid) to authenticated;
grant execute on function public.kpl_skip_current_player(uuid) to authenticated;
grant execute on function public.kpl_mark_unsold_and_advance(uuid) to authenticated;
grant execute on function public.kpl_start_next_auction_round() to authenticated;
grant execute on function public.kpl_place_bid(uuid, text, integer) to authenticated;
grant execute on function public.kpl_finalize_sale(uuid, text, integer) to authenticated;

notify pgrst, 'reload schema';
