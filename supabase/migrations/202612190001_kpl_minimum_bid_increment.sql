-- Enforce the KPL Season 4 minimum bid increase in the serialized bidding RPC.
-- Function-only migration: no auction rows, bids, or team balances are changed.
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
  if not exists (select 1 from public.kpl_admins where user_id = (select auth.uid())) then
    raise exception 'Only an approved KPL admin can place bids' using errcode = '42501';
  end if;
  if p_amount is null or p_amount <= 0 then raise exception 'Bid amount must be positive'; end if;

  -- Serialize bids for this auction before reading the current highest bid.
  select * into v_state from public.kpl_auction_state where id = true for update;
  if not found or not v_state.is_live then raise exception 'Auction is not live'; end if;
  if v_state.current_player_id is distinct from p_player_id then raise exception 'This player is no longer current'; end if;

  select * into v_player from public.kpl_players where id = p_player_id for update;
  if not found or v_player.status <> 'live' then raise exception 'Player is not live for bidding'; end if;
  if v_player.sold_team_id is not null or v_player.sold_price is not null then
    raise exception 'A player with a confirmed sale cannot receive bids';
  end if;
  select * into v_team from public.kpl_teams where id = p_team_id for update;
  if not found then raise exception 'Team not found'; end if;

  select amount into v_top_amount from public.kpl_bids
    where player_id = p_player_id
    order by amount desc, created_at desc, id desc
    limit 1;
  if not found then v_top_amount := v_player.base_price; end if;
  v_minimum_amount := v_top_amount + 500;
  if p_amount < v_minimum_amount then
    raise exception 'Bid must be at least % (500 above the current highest bid)', v_minimum_amount;
  end if;
  if exists (
    select 1 from public.kpl_bids
    where player_id = p_player_id and team_id = p_team_id and amount = p_amount
  ) then raise exception 'Duplicate bid rejected'; end if;
  if p_amount > v_team.budget_remaining then raise exception 'Bid exceeds team purse'; end if;

  insert into public.kpl_bids(player_id, team_id, amount, created_by)
    values (p_player_id, p_team_id, p_amount, (select auth.uid())) returning * into v_bid;
  return jsonb_build_object('id', v_bid.id, 'player_id', v_bid.player_id, 'team_id', v_bid.team_id,
    'amount', v_bid.amount, 'created_at', v_bid.created_at);
end;
$function$;
revoke all on function public.kpl_place_bid(uuid, text, integer) from public, anon;
grant execute on function public.kpl_place_bid(uuid, text, integer) to authenticated;
