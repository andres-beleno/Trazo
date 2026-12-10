-- =====================================================================
-- Trazo v2 · 12 · Garantías + reclamos · Prioridad por tiempo de importación
--
-- A) IMPORTACIÓN / EXPORTACIÓN
--    Cada requisición dice si lo que se pide es nacional, de importación o de
--    exportación y cuántos días tarda en llegar desde el proveedor hasta la
--    empresa (tránsito). Con eso:
--      holgura = (fecha necesaria − fecha de solicitud) − días de tránsito
--    · la anticipación de la prioridad se calcula con la holgura, no con el plazo
--    · holgura ≤ 0  → P1 (ya no alcanza a llegar a tiempo)
--    · holgura ≤ d2 → al menos P2
--    · el punto de reorden suma el tránsito al plazo de compra
--    · al elegir un proveedor importado se toma su tránsito típico
--    · el tránsito real (OC → recepción) se mide por proveedor
--
-- B) GARANTÍAS Y RECLAMOS
--    Almacén registra la garantía al recibir (meses, desde, serial, proveedor).
--    Si algo falla, el solicitante o un rol interno abre un reclamo con
--    evidencia; Compras/Almacén lo lleva: abierto → enviado al proveedor →
--    en revisión → resuelto (reparación, reemplazo, nota crédito, devolución)
--    o rechazado. Los reclamos que el proveedor acepta (resueltos) bajan su
--    calificación de calidad en el AHP.
-- Se puede correr más de una vez.
-- =====================================================================

-- ------------------------------------------------------------------ A) IMPORTACIÓN
insert into public.config_trazo (clave, valor, descripcion) values
 ('imp_transito_def', 45, 'Días de tránsito por defecto de una importación si el proveedor no tiene uno'),
 ('gar_aviso', 30, 'Días antes del vencimiento de una garantía en que se avisa')
on conflict (clave) do nothing;

alter table public.proveedores add column if not exists origen text not null default 'nacional';
alter table public.proveedores add column if not exists pais text;
alter table public.proveedores add column if not exists dias_transito smallint;
alter table public.proveedores drop constraint if exists prov_origen_ck;
alter table public.proveedores add constraint prov_origen_ck check (origen in ('nacional','importado'));
alter table public.proveedores drop constraint if exists prov_transito_ck;
alter table public.proveedores add constraint prov_transito_ck check (dias_transito is null or dias_transito between 1 and 365);

alter table public.requisiciones add column if not exists origen text;
alter table public.requisiciones add column if not exists dias_transito smallint;
alter table public.requisiciones add column if not exists holgura_dias int;
alter table public.requisiciones drop constraint if exists req_origen_ck;
alter table public.requisiciones add constraint req_origen_ck check (origen is null or origen in ('nacional','importacion','exportacion'));
alter table public.requisiciones drop constraint if exists req_transito_ck;
alter table public.requisiciones add constraint req_transito_ck check (dias_transito is null or dias_transito between 1 and 365);

create or replace function public.calcular_prioridad() returns trigger
language plpgsql security definer set search_path = public as $$
declare plazo int; pv public.proveedores; imp boolean;
begin
  -- al quedar con un proveedor importado, si la requisición no decía nada, se toma el tránsito del proveedor
  if new.proveedor_id is not null and coalesce(new.origen, 'nacional') = 'nacional'
     and (case when tg_op = 'INSERT' then true else new.proveedor_id is distinct from old.proveedor_id end) then
    select * into pv from public.proveedores where id = new.proveedor_id;
    if pv.origen = 'importado' then
      new.origen := 'importacion';
      new.dias_transito := coalesce(new.dias_transito, pv.dias_transito, cfg('imp_transito_def')::int);
    end if;
  end if;
  imp := coalesce(new.origen, 'nacional') <> 'nacional';
  if imp and new.dias_transito is null then new.dias_transito := cfg('imp_transito_def')::int; end if;
  if not imp then new.dias_transito := null; end if;
  plazo := case when new.fecha_necesaria is null then null else new.fecha_necesaria - new.fecha_solicitud end;
  new.holgura_dias := case when plazo is null then null else plazo - coalesce(new.dias_transito, 0) end;
  new.anticipacion := case when new.holgura_dias is null then 1 when new.holgura_dias <= cfg('d1') then 3 when new.holgura_dias <= cfg('d2') then 2 else 1 end;
  new.puntaje := round(cfg('w_io')*new.io + cfg('w_ssta')*new.ssta + cfg('w_antic')*new.anticipacion, 2);
  new.prioridad := case when new.io = 3 or new.puntaje >= cfg('p1') then 'P1' when new.puntaje >= cfg('p2') then 'P2' else 'P3' end;
  if imp and new.holgura_dias is not null then
    if new.holgura_dias <= 0 then new.prioridad := 'P1';
    elsif new.holgura_dias <= cfg('d2') and new.prioridad = 'P3' then new.prioridad := 'P2'; end if;
  end if;
  new.sla_dias := case new.prioridad when 'P1' then cfg('sla_p1') when 'P2' then cfg('sla_p2') else cfg('sla_p3') end;
  new.actualizado_en := now();
  return new;
end $$;
drop trigger if exists req_prioridad on public.requisiciones;
create trigger req_prioridad before insert or update of io, ssta, fecha_solicitud, fecha_necesaria, origen, dias_transito, proveedor_id
  on public.requisiciones for each row execute function public.calcular_prioridad();

-- Poner o cambiar el origen: roles internos siempre; el solicitante mientras pueda editar su solicitud
create or replace function public.asignar_origen(p_req bigint, p_origen text, p_dias int default null)
returns jsonb language plpgsql security definer set search_path = public as $$
declare r public.requisiciones; n public.requisiciones; o text := nullif(lower(trim(coalesce(p_origen,''))), '');
begin
  select * into r from public.requisiciones where id = p_req for update;
  if not found then raise exception 'Requisición no encontrada'; end if;
  if not (public.es_interno() or (r.solicitante_id = auth.uid() and public.req_editable_por_solicitante(p_req))) then
    raise exception 'No puede cambiar el origen de esta requisición';
  end if;
  if o is not null and o not in ('nacional','importacion','exportacion') then raise exception 'Origen no válido'; end if;
  if o in ('importacion','exportacion') and (p_dias is null or p_dias < 1 or p_dias > 365) then
    raise exception 'Escriba cuántos días tarda en llegar desde el proveedor (1 a 365)';
  end if;
  if r.origen is not distinct from o and (o is null or o = 'nacional' or r.dias_transito = p_dias) then
    return jsonb_build_object('prioridad', r.prioridad, 'holgura', r.holgura_dias);
  end if;
  update public.requisiciones set origen = o, dias_transito = case when o in ('importacion','exportacion') then p_dias end
  where id = p_req returning * into n;
  insert into public.historial(requisicion_id, de_estado, a_estado, accion, usuario)
  values (p_req, r.estado, r.estado,
          case when coalesce(o,'nacional') = 'nacional' then 'Origen: nacional'
               else 'Origen: ' || case o when 'importacion' then 'importación' else 'exportación' end
                    || ' · ' || p_dias || ' días de tránsito' end
          || case when n.prioridad <> r.prioridad then ' · prioridad ' || r.prioridad || ' → ' || n.prioridad else '' end, auth.uid());
  return jsonb_build_object('prioridad', n.prioridad, 'holgura', n.holgura_dias);
end $$;
grant execute on function public.asignar_origen(bigint, text, int) to authenticated;

-- Importaciones/exportaciones abiertas: cuándo llegan y si alcanzan la fecha necesaria (solo roles internos)
create or replace function public.importaciones_en_curso()
returns table (id bigint, numero int, descripcion text, estado text, prioridad text, origen text, dias_transito int,
               proveedor text, fecha_solicitud date, fecha_necesaria date, oc_fecha date, llega date, holgura int, atraso int)
language plpgsql stable security definer set search_path = public as $$
begin
  if not public.es_interno() then raise exception 'Solo roles internos'; end if;
  return query
  select r.id, r.numero::int, r.descripcion, r.estado::text, r.prioridad, r.origen, r.dias_transito::int, p.razon_social,
         r.fecha_solicitud, r.fecha_necesaria, r.oc_fecha,
         -- llegada: lo que comprometió el proveedor en la OC; si aún no hay OC, hoy + tránsito
         coalesce(r.fecha_compromiso, greatest(current_date, r.fecha_solicitud) + r.dias_transito) as llega,
         r.holgura_dias,
         case when r.fecha_necesaria is null then null
              else coalesce(r.fecha_compromiso, greatest(current_date, r.fecha_solicitud) + r.dias_transito) - r.fecha_necesaria end
  from public.requisiciones r left join public.proveedores p on p.id = r.proveedor_id
  where coalesce(r.origen,'nacional') <> 'nacional' and r.estado not in ('entregada','rechazada','anulada')
  order by 14 desc nulls last, r.numero;
end $$;
grant execute on function public.importaciones_en_curso() to authenticated;

-- Tránsito real por proveedor: días entre la OC y la recepción (solo roles internos)
create or replace function public.transito_real()
returns table (proveedor_id bigint, proveedor text, origen text, dias_declarados int, recepciones int, mediana numeric, maximo int)
language plpgsql stable security definer set search_path = public as $$
begin
  if not public.es_interno() then raise exception 'Solo roles internos'; end if;
  return query
  with d as (
    select r.proveedor_id, min(rc.fecha) - r.oc_fecha as dias
    from public.requisiciones r join public.recepciones rc on rc.requisicion_id = r.id
    where r.oc_fecha is not null and r.proveedor_id is not null
    group by r.id, r.proveedor_id, r.oc_fecha)
  select p.id, p.razon_social, p.origen, p.dias_transito::int, count(d.dias)::int,
         round((percentile_cont(0.5) within group (order by d.dias))::numeric, 1), max(d.dias)::int
  from public.proveedores p join d on d.proveedor_id = p.id
  group by p.id order by (p.origen = 'importado') desc, 6 desc nulls last;
end $$;
grant execute on function public.transito_real() to authenticated;

-- Reposición: si lo último que se pidió venía de importación, el plazo de compra suma el tránsito
drop view if exists public.v_reposicion;
create view public.v_reposicion with (security_invoker = true) as
with p as (select * from public.plazos_entrega()),
base as (
  select r.solicitante_id, r.id as requisicion_id, r.numero, r.area, r.centro_costo, r.creado_en,
         i.producto_id, i.descripcion, i.unidad, i.cantidad, i.dias_duracion,
         coalesce('p' || i.producto_id, 'd' || lower(trim(i.descripcion))) as clave,
         r.fecha_solicitud, r.entregada_en::date as entregado,
         case when coalesce(r.origen,'nacional') <> 'nacional' then coalesce(r.dias_transito, 0) else 0 end as transito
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
         case when c.hay_en_bodega then p.plazo_bodega else p.plazo_compra + c.transito end as plazo_entrega,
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
            else 'al_dia' end as estado,
       f.transito > 0 as importado, f.transito as dias_transito
from fin f
where not exists (
  select 1 from public.requisicion_items i2 join public.requisiciones r2 on r2.id = i2.requisicion_id
  where r2.solicitante_id = f.solicitante_id and r2.creado_en > f.creado_en
    and r2.estado not in ('rechazada','anulada')
    and coalesce('p' || i2.producto_id, 'd' || lower(trim(i2.descripcion))) = f.clave);
grant select on public.v_reposicion to authenticated;

-- ------------------------------------------------------------------ B) GARANTÍAS
create table if not exists public.garantias (
  id bigint generated always as identity primary key,
  requisicion_id bigint not null references public.requisiciones(id) on delete cascade,
  item_id bigint references public.requisicion_items(id) on delete set null,
  proveedor_id bigint references public.proveedores(id),
  descripcion text not null,
  serial text,
  meses smallint not null check (meses between 1 and 120),
  desde date not null,
  hasta date not null,
  condiciones text,
  registrado_por uuid default auth.uid(),
  creado_en timestamptz not null default now()
);
create index if not exists gar_req_idx on public.garantias(requisicion_id);
create index if not exists gar_hasta_idx on public.garantias(hasta);

create table if not exists public.reclamos_garantia (
  id bigint generated always as identity primary key,
  garantia_id bigint not null references public.garantias(id) on delete cascade,
  requisicion_id bigint not null references public.requisiciones(id) on delete cascade,
  proveedor_id bigint references public.proveedores(id),
  falla text not null,
  fecha_falla date not null default current_date,
  estado text not null default 'abierto',
  resolucion text,
  respuesta text,
  abierto_por uuid default auth.uid(),
  abierto_en timestamptz not null default now(),
  enviado_en timestamptz,
  cerrado_en timestamptz,
  constraint recl_estado_ck check (estado in ('abierto','enviado','en_revision','resuelto','rechazado')),
  constraint recl_resol_ck check (resolucion is null or resolucion in ('reparacion','reemplazo','nota_credito','devolucion'))
);
create index if not exists recl_gar_idx on public.reclamos_garantia(garantia_id);
create index if not exists recl_prov_idx on public.reclamos_garantia(proveedor_id, estado);

alter table public.garantias enable row level security;
alter table public.reclamos_garantia enable row level security;
drop policy if exists gar_leer on public.garantias;
create policy gar_leer on public.garantias for select to authenticated using (public.puede_ver_req(requisicion_id));
drop policy if exists recl_leer on public.reclamos_garantia;
create policy recl_leer on public.reclamos_garantia for select to authenticated using (public.puede_ver_req(requisicion_id));
grant select on public.garantias, public.reclamos_garantia to authenticated;
-- se escriben solo con las funciones de abajo (no hay políticas de insert/update)

-- Evidencias: certificado de garantía y fotos/soportes del reclamo
alter table public.adjuntos add column if not exists reclamo_id bigint references public.reclamos_garantia(id) on delete set null;
alter table public.adjuntos drop constraint if exists adjuntos_tipo_check;
alter table public.adjuntos add constraint adjuntos_tipo_check
  check (tipo in ('foto_producto','cotizacion','orden_compra','factura','fds','soporte_recepcion','garantia','reclamo','otro'));
drop policy if exists adj_subir on public.adjuntos;
create policy adj_subir on public.adjuntos for insert to authenticated with check (
  public.puede_ver_req(requisicion_id) and case tipo
    when 'foto_producto' then public.req_editable_por_solicitante(requisicion_id) or public.tiene_rol('compras')
    when 'cotizacion' then public.tiene_rol('compras')
    when 'orden_compra' then public.tiene_rol('compras')
    when 'factura' then public.tiene_rol('facturacion')
    when 'fds' then public.tiene_rol('almacen') or public.tiene_rol('compras')
    when 'soporte_recepcion' then public.tiene_rol('almacen')
    when 'garantia' then public.tiene_rol('almacen') or public.tiene_rol('compras')
    else true end);

-- Registrar garantías (al recibir o después): p_items = [{item_id, descripcion, meses, desde, serial, condiciones}]
create or replace function public.registrar_garantias(p_req bigint, p_items jsonb)
returns int language plpgsql security definer set search_path = public as $$
declare r public.requisiciones; x jsonb; n int := 0; m int; d date; it public.requisicion_items; descr text;
begin
  if not (public.tiene_rol('almacen') or public.tiene_rol('compras')) then raise exception 'Solo Almacén o Compras registran garantías'; end if;
  select * into r from public.requisiciones where id = p_req;
  if not found then raise exception 'Requisición no encontrada'; end if;
  if r.estado not in ('por_recibir','por_entregar','entregada') then
    raise exception 'La garantía se registra cuando ya llegó lo comprado (estado: %)', r.estado; end if;
  for x in select * from jsonb_array_elements(coalesce(p_items, '[]'::jsonb)) loop
    m := nullif(x->>'meses','')::int;
    if m is null or m = 0 then continue; end if;
    if m < 1 or m > 120 then raise exception 'Los meses de garantía van de 1 a 120'; end if;
    d := coalesce(nullif(x->>'desde','')::date, current_date);
    if d > current_date then raise exception 'La garantía no puede empezar en una fecha futura'; end if;
    it := null;
    if nullif(x->>'item_id','') is not null then
      select * into it from public.requisicion_items where id = (x->>'item_id')::bigint and requisicion_id = p_req;
      if not found then raise exception 'El ítem no es de esta requisición'; end if;
    end if;
    descr := coalesce(nullif(trim(x->>'descripcion'),''), it.descripcion);
    if descr is null then raise exception 'Escriba qué cubre la garantía'; end if;
    insert into public.garantias (requisicion_id, item_id, proveedor_id, descripcion, serial, meses, desde, hasta, condiciones)
    values (p_req, it.id, r.proveedor_id, descr, nullif(trim(x->>'serial'),''), m, d,
            (d + make_interval(months => m))::date, nullif(trim(x->>'condiciones'),''));
    n := n + 1;
  end loop;
  if n > 0 then
    insert into public.historial(requisicion_id, de_estado, a_estado, accion, usuario)
    values (p_req, r.estado, r.estado, n || ' garantía' || case when n > 1 then 's registradas' else ' registrada' end, auth.uid());
  end if;
  return n;
end $$;
grant execute on function public.registrar_garantias(bigint, jsonb) to authenticated;

-- Abrir reclamo: el solicitante de la requisición o un rol interno, con la garantía vigente
create or replace function public.abrir_reclamo(p_garantia bigint, p_falla text, p_fecha date default null)
returns bigint language plpgsql security definer set search_path = public as $$
declare g public.garantias; r public.requisiciones; idr bigint; f date := coalesce(p_fecha, current_date);
begin
  select * into g from public.garantias where id = p_garantia;
  if not found then raise exception 'Garantía no encontrada'; end if;
  select * into r from public.requisiciones where id = g.requisicion_id;
  if not (public.es_interno() or r.solicitante_id = auth.uid()) then raise exception 'No puede reclamar esta garantía'; end if;
  if length(trim(coalesce(p_falla,''))) < 5 then raise exception 'Describa la falla'; end if;
  if f > current_date then raise exception 'La fecha de la falla no puede ser futura'; end if;
  if f < g.desde then raise exception 'La falla no puede ser antes del inicio de la garantía'; end if;
  if f > g.hasta then raise exception 'La garantía venció el %: ya no cubre esta falla', to_char(g.hasta, 'DD/MM/YYYY'); end if;
  if exists (select 1 from public.reclamos_garantia where garantia_id = g.id and estado in ('abierto','enviado','en_revision')) then
    raise exception 'Ya hay un reclamo abierto para esta garantía'; end if;
  insert into public.reclamos_garantia (garantia_id, requisicion_id, proveedor_id, falla, fecha_falla)
  values (g.id, g.requisicion_id, g.proveedor_id, trim(p_falla), f) returning id into idr;
  insert into public.historial(requisicion_id, de_estado, a_estado, accion, comentario, usuario)
  values (g.requisicion_id, r.estado, r.estado, 'Reclamo de garantía #' || idr || ' abierto: ' || g.descripcion, trim(p_falla), auth.uid());
  return idr;
end $$;
grant execute on function public.abrir_reclamo(bigint, text, date) to authenticated;

-- Avanzar el reclamo (Compras o Almacén): enviado → en_revision → resuelto / rechazado
create or replace function public.avanzar_reclamo(p_reclamo bigint, p_estado text, p_resolucion text default null, p_respuesta text default null)
returns void language plpgsql security definer set search_path = public as $$
declare c public.reclamos_garantia; r public.requisiciones; t text;
begin
  if not (public.tiene_rol('compras') or public.tiene_rol('almacen')) then raise exception 'Solo Compras o Almacén llevan los reclamos'; end if;
  select * into c from public.reclamos_garantia where id = p_reclamo for update;
  if not found then raise exception 'Reclamo no encontrado'; end if;
  if c.estado in ('resuelto','rechazado') then raise exception 'El reclamo ya está cerrado'; end if;
  if p_estado not in ('enviado','en_revision','resuelto','rechazado') then raise exception 'Estado no válido'; end if;
  if p_estado = 'enviado' and c.estado <> 'abierto' then raise exception 'Ya se había enviado al proveedor'; end if;
  if p_estado = 'en_revision' and c.estado = 'en_revision' then raise exception 'Ya está en revisión'; end if;
  if p_estado = 'resuelto' and coalesce(p_resolucion,'') not in ('reparacion','reemplazo','nota_credito','devolucion') then
    raise exception 'Diga cómo respondió el proveedor: reparación, reemplazo, nota crédito o devolución'; end if;
  if p_estado = 'rechazado' and length(trim(coalesce(p_respuesta,''))) < 5 then
    raise exception 'Escriba por qué el proveedor rechazó el reclamo'; end if;
  update public.reclamos_garantia set
    estado = p_estado,
    resolucion = case when p_estado = 'resuelto' then p_resolucion else resolucion end,
    respuesta = coalesce(nullif(trim(p_respuesta),''), respuesta),
    enviado_en = coalesce(enviado_en, case when p_estado <> 'abierto' then now() end),
    cerrado_en = case when p_estado in ('resuelto','rechazado') then now() end
  where id = p_reclamo;
  select * into r from public.requisiciones where id = c.requisicion_id;
  t := case p_estado when 'enviado' then 'enviado al proveedor' when 'en_revision' then 'en revisión del proveedor'
         when 'resuelto' then 'resuelto: ' || case p_resolucion when 'reparacion' then 'reparación' when 'reemplazo' then 'reemplazo'
                                                 when 'nota_credito' then 'nota crédito' else 'devolución del dinero' end
         else 'rechazado por el proveedor' end;
  insert into public.historial(requisicion_id, de_estado, a_estado, accion, comentario, usuario)
  values (c.requisicion_id, r.estado, r.estado, 'Reclamo de garantía #' || c.id || ' ' || t, nullif(trim(p_respuesta),''), auth.uid());
end $$;
grant execute on function public.avanzar_reclamo(bigint, text, text, text) to authenticated;

-- Garantías con su estado (vigente / por vencer / vencida) y sus reclamos
create or replace view public.v_garantias with (security_invoker = true) as
select g.id, g.requisicion_id, r.numero, r.descripcion as requisicion, r.area, r.proyecto, r.solicitante_id,
       g.item_id, g.descripcion, g.serial, g.meses, g.desde, g.hasta, g.condiciones, g.proveedor_id,
       (select razon_social from public.proveedores p where p.id = g.proveedor_id) as proveedor,
       g.hasta - current_date as dias_restantes,
       case when g.hasta < current_date then 'vencida'
            when g.hasta - current_date <= coalesce(cfg('gar_aviso'), 30) then 'por_vencer'
            else 'vigente' end as estado,
       (select count(*) from public.reclamos_garantia c where c.garantia_id = g.id)::int as reclamos,
       (select count(*) from public.reclamos_garantia c where c.garantia_id = g.id and c.estado in ('abierto','enviado','en_revision'))::int as reclamos_abiertos,
       g.creado_en
from public.garantias g join public.requisiciones r on r.id = g.requisicion_id;
grant select on public.v_garantias to authenticated;

create or replace view public.v_reclamos with (security_invoker = true) as
select c.*, g.descripcion, g.serial, g.hasta, r.numero, r.descripcion as requisicion, r.solicitante_id,
       (select razon_social from public.proveedores p where p.id = c.proveedor_id) as proveedor,
       round(extract(epoch from (coalesce(c.cerrado_en, now()) - c.abierto_en)) / 86400.0, 1) as dias_abierto
from public.reclamos_garantia c join public.garantias g on g.id = c.garantia_id join public.requisiciones r on r.id = c.requisicion_id;
grant select on public.v_reclamos to authenticated;

-- Calidad del proveedor: los reclamos de garantía que el proveedor aceptó cuentan como no conformes
create or replace view public.v_desempeno_proveedor with (security_invoker = true) as
with rc as (
  select proveedor_id, count(*) as recepciones,
         avg(case when a_tiempo then 1.0 else 0 end) as a_tiempo,
         sum(case when conforme then 1 else 0 end) as conformes
  from public.recepciones where proveedor_id is not null group by proveedor_id),
cl as (
  select proveedor_id, count(*) as reclamos, count(*) filter (where estado = 'resuelto') as procedentes,
         count(*) filter (where estado in ('abierto','enviado','en_revision')) as abiertos
  from public.reclamos_garantia where proveedor_id is not null group by proveedor_id)
select rc.proveedor_id, rc.recepciones,
       round(rc.a_tiempo, 3) as pct_a_tiempo,
       round(greatest(0, rc.conformes - coalesce(cl.procedentes, 0))::numeric / rc.recepciones, 3) as pct_conforme,
       coalesce(cl.reclamos, 0)::int as reclamos, coalesce(cl.procedentes, 0)::int as reclamos_procedentes,
       coalesce(cl.abiertos, 0)::int as reclamos_abiertos
from rc left join cl on cl.proveedor_id = rc.proveedor_id;

create or replace view public.v_ranking_proveedores with (security_invoker = true) as
with s as (
  select proveedor_id,
         count(*) filter (where calif_efectiva is null) as faltantes,
         round(sum(peso * calif_efectiva) / 5 * 100, 1) as puntaje,
         min(calif_efectiva) filter (where es_sst) as calif_sst
  from public.v_calificacion_efectiva group by proveedor_id)
select p.id as proveedor_id, p.razon_social, p.nit, p.categoria,
       case when s.faltantes > 0 then null else s.puntaje end as puntaje,
       s.calif_sst,
       case when s.faltantes > 0 or s.faltantes is null then 'sin_evaluar'
            when s.puntaje >= cfg('prov_apto') and coalesce(s.calif_sst,0) >= cfg('prov_min_sst') then 'apto'
            when s.puntaje >= cfg('prov_condicionado') then 'condicionado'
            else 'no_apto' end as estado,
       coalesce(d.recepciones,0) as recepciones, d.pct_a_tiempo, d.pct_conforme,
       rank() over (order by case when s.faltantes > 0 then null else s.puntaje end desc nulls last) as posicion,
       coalesce(d.reclamos, 0) as reclamos, coalesce(d.reclamos_procedentes, 0) as reclamos_procedentes,
       p.origen, p.pais, p.dias_transito
from public.proveedores p
left join s on s.proveedor_id = p.id
left join public.v_desempeno_proveedor d on d.proveedor_id = p.id
where p.activo;

select (select count(*) from public.garantias) as garantias,
       (select count(*) from public.requisiciones where coalesce(origen,'nacional') <> 'nacional') as importaciones,
       (select count(*) from public.v_ranking_proveedores) as proveedores;
