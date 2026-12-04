-- =====================================================================
-- Trazo v2 · 09 · Punto de reorden de lo que piden los operarios
-- Problema: piden cuando ya se les acabó. Al pedir, cada ítem puede llevar
-- "¿cuánto le dura?" y la solicitud dice si ya se había acabado.
-- Con eso y el tiempo real de entrega medido en Trazo se calcula, por persona
-- y producto, cuándo se le acaba y desde qué día debe volver a pedir:
--   consumo diario      d = cantidad / días que le dura
--   se acaba            = fecha de entrega + días que le dura
--   pedir desde         = se acaba − (plazo de entrega + colchón)
--   plazo de entrega    = mediana real de días entre pedir y recibir (180 días)
--                         · por compra (con OC) o · desde bodega si hay existencias
--   colchón             = percentil 80 − mediana del plazo por compra (mínimo 2 días)
-- Si la persona ya lo había pedido antes, los días que le dura se ajustan con el
-- intervalo real entre sus pedidos (promedio de lo que dijo y lo observado).
-- Se puede correr más de una vez.
-- =====================================================================

alter table public.requisicion_items add column if not exists dias_duracion smallint;
alter table public.requisicion_items drop constraint if exists items_dias_duracion_ck;
alter table public.requisicion_items add constraint items_dias_duracion_ck check (dias_duracion is null or dias_duracion between 1 and 365);

alter table public.requisiciones add column if not exists existencia_al_pedir text;
alter table public.requisiciones drop constraint if exists req_existencia_ck;
alter table public.requisiciones add constraint req_existencia_ck check (existencia_al_pedir is null or existencia_al_pedir in ('agotado','poco','con_tiempo'));

-- Plazos reales de entrega (solo agregados: cualquiera puede consultarlos)
create or replace function public.plazos_entrega()
returns table (plazo_compra numeric, plazo_bodega numeric, colchon_compra numeric, n_compras int)
language sql stable security definer set search_path = public as $$
  with d as (
    select extract(epoch from (entregada_en - creado_en)) / 86400.0 as dias, oc_numero is not null as compra
    from public.requisiciones
    where estado = 'entregada' and entregada_en is not null and v1_id is null
      and creado_en > now() - interval '180 days')
  select coalesce(round((percentile_cont(0.5) within group (order by dias) filter (where compra))::numeric, 1), 10),
         coalesce(round((percentile_cont(0.5) within group (order by dias) filter (where not compra))::numeric, 1), 2),
         greatest(2, coalesce(round((percentile_cont(0.8) within group (order by dias) filter (where compra)
                                   - percentile_cont(0.5) within group (order by dias) filter (where compra))::numeric, 1), 3)),
         (count(*) filter (where compra))::int
  from d $$;
grant execute on function public.plazos_entrega() to authenticated;

-- Reposición por persona y producto (cada quien ve lo suyo; los roles internos ven todo)
drop view if exists public.v_reposicion;
create view public.v_reposicion with (security_invoker = true) as
with p as (select * from public.plazos_entrega()),
base as (
  select r.solicitante_id, r.id as requisicion_id, r.numero, r.area, r.centro_costo, r.creado_en,
         i.producto_id, i.descripcion, i.unidad, i.cantidad, i.dias_duracion,
         coalesce('p' || i.producto_id, 'd' || lower(trim(i.descripcion))) as clave,
         r.fecha_solicitud, r.entregada_en::date as entregado
  from public.requisicion_items i join public.requisiciones r on r.id = i.requisicion_id
  where r.estado = 'entregada' and r.entregada_en is not null and i.dias_duracion is not null),
ult as (
  select b.*,
         lag(b.fecha_solicitud) over (partition by b.solicitante_id, b.clave order by b.fecha_solicitud, b.requisicion_id) as anterior,
         row_number() over (partition by b.solicitante_id, b.clave order by b.entregado desc, b.requisicion_id desc) as rn
  from base b),
calc as (
  select u.*,
         case when u.anterior is not null and u.fecha_solicitud - u.anterior between 1 and 730
              then greatest(1, round((u.dias_duracion + (u.fecha_solicitud - u.anterior)) / 2.0))::int
              else u.dias_duracion::int end as dias_efectivos,
         case when u.producto_id is not null and exists (select 1 from public.v_existencias x where x.producto_id = u.producto_id and x.saldo >= u.cantidad)
              then true else false end as hay_en_bodega
  from ult u where u.rn = 1),
fin as (
  select c.*,
         case when c.hay_en_bodega then p.plazo_bodega else p.plazo_compra end as plazo_entrega,
         case when c.hay_en_bodega then 1 else p.colchon_compra end as colchon
  from calc c, p)
select f.solicitante_id, f.requisicion_id, f.numero, f.area, f.centro_costo, f.producto_id, f.descripcion, f.unidad,
       f.cantidad, f.dias_duracion, f.dias_efectivos, f.entregado,
       round(f.cantidad / f.dias_efectivos, 3) as consumo_diario,
       f.entregado + f.dias_efectivos as se_acaba,
       f.plazo_entrega, f.colchon, f.hay_en_bodega,
       f.entregado + f.dias_efectivos - ceil(f.plazo_entrega + f.colchon)::int as pedir_desde,
       case when current_date >= f.entregado + f.dias_efectivos then 'agotado'
            when current_date > f.entregado + f.dias_efectivos - ceil(f.plazo_entrega)::int then 'tarde'
            when current_date >= f.entregado + f.dias_efectivos - ceil(f.plazo_entrega + f.colchon)::int then 'pida_ya'
            when current_date >= f.entregado + f.dias_efectivos - ceil(f.plazo_entrega + f.colchon)::int - 7 then 'pronto'
            else 'al_dia' end as estado
from fin f
where not exists (  -- ya lo volvió a pedir
  select 1 from public.requisicion_items i2 join public.requisiciones r2 on r2.id = i2.requisicion_id
  where r2.solicitante_id = f.solicitante_id and r2.creado_en > f.creado_en
    and r2.estado not in ('rechazada','anulada')
    and coalesce('p' || i2.producto_id, 'd' || lower(trim(i2.descripcion))) = f.clave);
grant select on public.v_reposicion to authenticated;

-- ¿Se pide a tiempo? Por mes y área (solo roles internos)
create or replace function public.indicador_a_tiempo(p_meses int default 6)
returns table (mes date, area text, total int, agotado int, poco int, con_tiempo int, sin_dato int, sin_margen int)
language plpgsql stable security definer set search_path = public as $$
declare pc numeric;
begin
  if not public.es_interno() then raise exception 'Solo roles internos'; end if;
  select plazo_compra into pc from public.plazos_entrega();
  return query
  select date_trunc('month', r.fecha_solicitud)::date, r.area, count(*)::int,
         count(*) filter (where r.existencia_al_pedir = 'agotado')::int,
         count(*) filter (where r.existencia_al_pedir = 'poco')::int,
         count(*) filter (where r.existencia_al_pedir = 'con_tiempo')::int,
         count(*) filter (where r.existencia_al_pedir is null)::int,
         -- pidió con menos días de los que tarda una compra
         count(*) filter (where r.fecha_necesaria is not null and r.fecha_necesaria - r.fecha_solicitud < pc)::int
  from public.requisiciones r
  where r.fecha_solicitud >= (date_trunc('month', current_date) - make_interval(months => p_meses - 1))::date
    and r.estado <> 'anulada'
  group by 1, 2;
end $$;
grant execute on function public.indicador_a_tiempo(int) to authenticated;

-- Lo que se pide seguido y no se tiene en bodega: candidatos a manejar con punto de reorden en Almacén
create or replace function public.candidatos_bodega(p_dias int default 90, p_min int default 3)
returns table (descripcion text, producto_id bigint, codigo text, unidad text, veces int, personas int,
               areas text, cantidad_total numeric, consumo_mensual numeric, en_catalogo boolean, stock_minimo numeric, ultima date)
language plpgsql stable security definer set search_path = public as $$
begin
  if not public.es_interno() then raise exception 'Solo roles internos'; end if;
  return query
  with it as (
    select coalesce('p' || i.producto_id, 'd' || lower(trim(i.descripcion))) as clave,
           i.producto_id, i.descripcion, i.unidad, i.cantidad, r.id as rid, r.solicitante_id, r.area, r.fecha_solicitud
    from public.requisicion_items i join public.requisiciones r on r.id = i.requisicion_id
    where r.fecha_solicitud >= current_date - p_dias and r.estado not in ('anulada','rechazada'))
  select max(it.descripcion), max(it.producto_id), max(pr.codigo), max(coalesce(pr.unidad, it.unidad)),
         count(distinct it.rid)::int, count(distinct it.solicitante_id)::int,
         string_agg(distinct it.area, ', '), sum(it.cantidad),
         round(sum(it.cantidad) / greatest(p_dias, 1) * 30, 1),
         bool_or(it.producto_id is not null), max(pr.stock_minimo), max(it.fecha_solicitud)
  from it left join public.productos pr on pr.id = it.producto_id
  group by it.clave
  having count(distinct it.rid) >= p_min and coalesce(max(pr.stock_minimo), 0) = 0
  order by count(distinct it.rid) desc, sum(it.cantidad) desc
  limit 30;
end $$;
grant execute on function public.candidatos_bodega(int, int) to authenticated;

select (select plazo_compra from public.plazos_entrega()) as plazo_compra_dias,
       (select colchon_compra from public.plazos_entrega()) as colchon_dias,
       (select count(*) from public.v_reposicion) as recordatorios;
