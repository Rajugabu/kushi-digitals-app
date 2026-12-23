-- Atomic admin actions for skipping no-bid players and re-auctioning unsold players.
create or replace function public.kpl_select_current_player(p_player_id uuid)
returns void
language plpgsql
security definer
set search_path = ''
as $function$
declare
  v_state public.kpl_auction_state%rowtype;
  v_player public.kpl_players%rowtype;
  v_now timestamptz;
begin
  if not exists (
    select 1 from public.kpl_admins where user_id = (select auth.uid())
  ) then
    raise exception 'Only an approved KPL admin can select players' using errcode = '42501';
  end if;

  select * into v_state from public.kpl_auction_state where id = true for update;
  if not found then raise exception 'Auction state not found'; end if;

  select * into v_player from public.kpl_players where id = p_player_id for update;
  if not found then raise exception 'Player not found'; end if;
  v_now := clock_timestamp();
  if v_player.status = 'sold' or v_player.sold_team_id is not null or v_player.sold_price is not null then
    raise exception 'A player with a confirmed sale cannot be selected';
  end if;
  if exists (
    select 1
    from public.kpl_players sold
    where sold.id <> p_player_id
      and sold.status = 'sold'
      and lower(btrim(sold.player_name)) = lower(btrim(v_player.player_name))
      and btrim(v_player.player_name) <> ''
  ) then
    raise exception 'A player with a confirmed sale cannot be selected';
  end if;

  if v_player.status = 'unsold' then
    if v_state.is_live then raise exception 'End the main auction before re-auctioning unsold players'; end if;
    if exists (
      select 1
      from public.kpl_players pending
      where pending.id <> p_player_id
        and pending.status in ('pending', 'live')
        and pending.sold_team_id is null
        and pending.sold_price is null
        and not exists (
          select 1
          from public.kpl_players sold
          where sold.id <> pending.id
            and sold.status = 'sold'
            and lower(btrim(sold.player_name)) = lower(btrim(pending.player_name))
            and btrim(pending.player_name) <> ''
        )
    ) then
      raise exception 'Complete the main auction before re-auctioning unsold players';
    end if;
    update public.kpl_players
      set status = 'pending', updated_at = v_now
      where id = p_player_id;
  elsif v_player.status = 'pending' then
    null;
  elsif v_player.status = 'live' and v_state.current_player_id = p_player_id then
    return;
  else
    raise exception 'Choose an eligible PENDING player';
  end if;

  if v_state.current_player_id is not null and v_state.current_player_id <> p_player_id then
    update public.kpl_players
      set status = 'pending', updated_at = v_now
      where id = v_state.current_player_id
        and status = 'live'
        and sold_team_id is null
        and sold_price is null;
  end if;

  update public.kpl_players
    set status = 'live', updated_at = v_now
    where id = p_player_id
      and status in ('pending', 'unsold');

  update public.kpl_auction_state
    set current_player_id = p_player_id, updated_at = v_now
    where id = true;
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
  v_next_player_id uuid;
  v_now timestamptz;
begin
  if not exists (
    select 1 from public.kpl_admins where user_id = (select auth.uid())
  ) then
    raise exception 'Only an approved KPL admin can mark players unsold' using errcode = '42501';
  end if;

  select * into v_state from public.kpl_auction_state where id = true for update;
  if not found or not v_state.is_live or v_state.current_player_id is distinct from p_player_id then
    raise exception 'Player is no longer the current live auction player';
  end if;

  select * into v_player from public.kpl_players where id = p_player_id for update;
  if not found or v_player.status <> 'live' then
    raise exception 'Player is not live for bidding';
  end if;
  if v_player.sold_team_id is not null or v_player.sold_price is not null then
    raise exception 'A player with a confirmed sale cannot be marked unsold';
  end if;
  if exists (
    select 1
    from public.kpl_players sold
    where sold.id <> p_player_id
      and sold.status = 'sold'
      and lower(btrim(sold.player_name)) = lower(btrim(v_player.player_name))
      and btrim(v_player.player_name) <> ''
  ) then
    raise exception 'A player with a confirmed sale cannot be marked unsold';
  end if;
  if exists (
    select 1
    from public.kpl_bids
    where player_id = p_player_id
      and (v_player.updated_at is null or created_at >= v_player.updated_at)
  ) then
    raise exception 'This player has received bids in the current auction';
  end if;

  v_now := clock_timestamp();
  update public.kpl_players
    set status = 'unsold', sold_team_id = null, sold_price = null, updated_at = v_now
    where id = p_player_id;

  select pending.id into v_next_player_id
  from public.kpl_players pending
  where pending.status = 'pending'
    and pending.sold_team_id is null
    and pending.sold_price is null
    and not exists (
      select 1
      from public.kpl_players sold
      where sold.id <> pending.id
        and sold.status = 'sold'
        and lower(btrim(sold.player_name)) = lower(btrim(pending.player_name))
        and btrim(pending.player_name) <> ''
    )
  order by pending.created_at, pending.player_number, pending.id
  limit 1
  for update;

  if v_next_player_id is not null then
    update public.kpl_players
      set status = 'live', updated_at = v_now
      where id = v_next_player_id
        and status = 'pending'
        and sold_team_id is null
        and sold_price is null;
  end if;

  update public.kpl_auction_state
    set current_player_id = v_next_player_id, updated_at = v_now
    where id = true;

  return v_next_player_id;
end;
$function$;

create or replace function public.kpl_place_bid(p_player_id uuid, p_team_id text, p_amount integer)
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
    raise exception 'Only an approved KPL admin can place bids' using errcode = '42501';
  end if;
  if p_amount is null or p_amount <= 0 then raise exception 'Bid amount must be positive'; end if;

  select * into v_state from public.kpl_auction_state where id = true for update;
  if not found or not v_state.is_live then raise exception 'Auction is not live'; end if;
  if v_state.current_player_id is distinct from p_player_id then
    raise exception 'This player is no longer current';
  end if;

  select * into v_player from public.kpl_players where id = p_player_id for update;
  if not found or v_player.status <> 'live' then raise exception 'Player is not live for bidding'; end if;
  if v_player.sold_team_id is not null or v_player.sold_price is not null then
    raise exception 'A player with a confirmed sale cannot receive bids';
  end if;
  select * into v_team from public.kpl_teams where id = p_team_id for update;
  if not found then raise exception 'Team not found'; end if;

  select amount into v_top_amount
  from public.kpl_bids
  where player_id = p_player_id
    and (v_player.updated_at is null or created_at >= v_player.updated_at)
  order by amount desc, created_at desc, id desc
  limit 1;
  if not found then v_top_amount := v_player.base_price; end if;
  v_minimum_amount := v_top_amount + 500;
  if p_amount < v_minimum_amount then
    raise exception 'Bid must be at least % (500 above the current highest bid)', v_minimum_amount;
  end if;
  if exists (
    select 1
    from public.kpl_bids
    where player_id = p_player_id and team_id = p_team_id and amount = p_amount
  ) then raise exception 'Duplicate bid rejected'; end if;
  if p_amount > v_team.budget_remaining then raise exception 'Bid exceeds team purse'; end if;

  insert into public.kpl_bids(player_id, team_id, amount, created_by, created_at)
    values (p_player_id, p_team_id, p_amount, (select auth.uid()), clock_timestamp())
    returning * into v_bid;
  return jsonb_build_object('id', v_bid.id, 'player_id', v_bid.player_id, 'team_id', v_bid.team_id,
    'amount', v_bid.amount, 'created_at', v_bid.created_at);
end;
$function$;

create or replace function public.kpl_finalize_sale(p_player_id uuid, p_team_id text, p_amount integer)
returns void
language plpgsql
security invoker
set search_path = ''
as $function$
declare
  v_player public.kpl_players%rowtype;
  v_team public.kpl_teams%rowtype;
  v_state public.kpl_auction_state%rowtype;
  v_top_bid public.kpl_bids%rowtype;
  v_top_amount integer;
begin
  if not exists (
    select 1 from public.kpl_admins where user_id = (select auth.uid())
  ) then
    raise exception 'Only KPL admin can finalize a sale' using errcode = '42501';
  end if;

  select * into v_state from public.kpl_auction_state where id = true for update;
  if not found or not v_state.is_live or v_state.current_player_id is distinct from p_player_id then
    raise exception 'Player is no longer current';
  end if;

  select * into v_player from public.kpl_players where id = p_player_id for update;
  if not found then raise exception 'Player not found'; end if;
  if v_player.status = 'sold' or v_player.sold_team_id is not null or v_player.sold_price is not null then
    raise exception 'Player is already sold';
  end if;
  if v_player.status <> 'live' then raise exception 'Player is not the live auction player'; end if;
  if p_amount is null or p_amount <= 0 then raise exception 'Sale amount must be positive'; end if;

  select * into v_top_bid
  from public.kpl_bids
  where player_id = p_player_id
    and v_player.updated_at is not null
    and created_at >= v_player.updated_at
  order by amount desc, created_at desc, id desc
  limit 1;
  if found then
    v_top_amount := v_top_bid.amount;
    if v_top_bid.team_id <> p_team_id or v_top_bid.amount <> p_amount then
      raise exception 'Sale must match the current highest bid and team';
    end if;
  else
    if exists (select 1 from public.kpl_bids where player_id = p_player_id) then
      raise exception 'No bids were received in the current auction';
    end if;
    v_top_amount := v_player.base_price;
    if p_amount <> v_top_amount then raise exception 'No bids exist; sale amount must equal base price'; end if;
  end if;

  select * into v_team from public.kpl_teams where id = p_team_id for update;
  if not found then raise exception 'Team not found'; end if;
  if v_team.budget_remaining < v_top_amount then raise exception 'Insufficient team budget'; end if;
  update public.kpl_teams set budget_remaining = budget_remaining - v_top_amount where id = p_team_id;
  update public.kpl_players
    set status = 'sold', sold_team_id = p_team_id, sold_price = v_top_amount, updated_at = now()
    where id = p_player_id;
  if not exists (
    select 1
    from public.kpl_bids
    where player_id = p_player_id and team_id = p_team_id and amount = v_top_amount
  ) then
    insert into public.kpl_bids(player_id, team_id, amount, created_by)
      values (p_player_id, p_team_id, v_top_amount, (select auth.uid()));
  end if;
end;
$function$;

revoke all on function public.kpl_select_current_player(uuid) from public, anon;
grant execute on function public.kpl_select_current_player(uuid) to authenticated;
revoke all on function public.kpl_mark_unsold_and_advance(uuid) from public, anon;
grant execute on function public.kpl_mark_unsold_and_advance(uuid) to authenticated;
revoke all on function public.kpl_place_bid(uuid, text, integer) from public, anon;
grant execute on function public.kpl_place_bid(uuid, text, integer) to authenticated;
revoke all on function public.kpl_finalize_sale(uuid, text, integer) from public, anon;
grant execute on function public.kpl_finalize_sale(uuid, text, integer) to authenticated;
