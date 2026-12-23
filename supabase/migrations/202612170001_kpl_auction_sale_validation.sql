-- KPL auction security and sale validation. Existing auction rows are preserved.
create or replace function public.kpl_finalize_sale(p_player_id uuid, p_team_id text, p_amount integer)
returns void
language plpgsql
security invoker
set search_path = ''
as $function$
declare
  v_player public.kpl_players%rowtype;
  v_team public.kpl_teams%rowtype;
  v_top_bid public.kpl_bids%rowtype;
begin
  if not exists (
    select 1 from public.kpl_admins where user_id = (select auth.uid())
  ) then
    raise exception 'Only KPL admin can finalize a sale' using errcode = '42501';
  end if;
  if p_amount is null or p_amount <= 0 then
    raise exception 'Sale amount must be positive';
  end if;
  select * into v_player from public.kpl_players where id = p_player_id for update;
  if not found then raise exception 'Player not found'; end if;
  if v_player.status = 'sold' then raise exception 'Player is already sold'; end if;
  if v_player.status <> 'live' then raise exception 'Player is not the live auction player'; end if;
  if p_amount < v_player.base_price then raise exception 'Sale amount is below base price'; end if;
  select * into v_top_bid from public.kpl_bids
    where player_id = p_player_id order by amount desc, created_at desc limit 1;
  if found and (v_top_bid.team_id <> p_team_id or v_top_bid.amount <> p_amount) then
    raise exception 'Sale must match the current highest bid and team';
  end if;
  if not found and exists (select 1 from public.kpl_bids where player_id = p_player_id) then
    raise exception 'Unable to determine highest bid';
  end if;
  select * into v_team from public.kpl_teams where id = p_team_id for update;
  if not found then raise exception 'Team not found'; end if;
  if v_team.budget_remaining < p_amount then raise exception 'Insufficient team budget'; end if;
  update public.kpl_teams set budget_remaining = budget_remaining - p_amount where id = p_team_id;
  update public.kpl_players set status = 'sold', sold_team_id = p_team_id, sold_price = p_amount, updated_at = now() where id = p_player_id;
  if not exists (select 1 from public.kpl_bids where player_id = p_player_id and team_id = p_team_id and amount = p_amount) then
    insert into public.kpl_bids(player_id, team_id, amount, created_by) values (p_player_id, p_team_id, p_amount, (select auth.uid()));
  end if;
end;
$function$;
