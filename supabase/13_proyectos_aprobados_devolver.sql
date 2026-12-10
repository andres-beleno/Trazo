-- =====================================================================
-- Trazo v2 · 13 · Proyectos aprobados, proyecto por ítem, formato F-CO-001
--                  y devolver a cualquier paso anterior
--
-- A) PROYECTOS
--    · Catálogo de proyectos con centro de costo, cliente, empresa y lugar de entrega.
--    · Cualquiera puede proponer un proyecto; queda PENDIENTE.
--    · Lo aprueba el administrador o un validador de nivel 3 (Gerencia general),
--      y para aprobarlo se exige el centro de costo contable.
--    · Solo se puede pedir para un proyecto APROBADO (y es obligatorio si
--      config_trazo.proyecto_obligatorio = 1).
--    · Cada ítem puede ir a otro proyecto aprobado (por defecto, el de la solicitud).
--    · Los nombres de proyecto que ya existían en requisiciones quedan aprobados.
-- B) FORMATO F-CO-001: lugar de entrega en la solicitud y proveedor sugerido por ítem.
-- C) DEVOLVER: desde cualquier paso se puede devolver a uno anterior (validación →
--    inventario, factura → orden de compra, recepción → factura, etc.). Lo que ya
--    se había hecho en los pasos que se repiten se deshace: despachos de bodega
--    vuelven al inventario, la OC, la factura y la recepción se borran de la
--    requisición (todo queda en el historial).
-- D) Requisiciones de ejemplo (es_demo) que no cuentan en bandejas ni indicadores.
-- Se puede correr más de una vez.
-- =====================================================================

insert into public.config_trazo (clave, valor, descripcion) values
 ('proyecto_obligatorio', 1, '1 = toda solicitud nueva debe ir a un proyecto aprobado; 0 = opcional'),
 ('proy_nivel_aprueba', 3, 'Nivel de validador que aprueba proyectos (además del administrador)')
on conflict (clave) do nothing;

-- ------------------------------------------------------------------ A) PROYECTOS
create table if not exists public.proyectos (
  id bigint generated always as identity primary key,
  nombre text not null,
  centro_costo text,
  cliente text,
  empresa text,
  lugar_entrega text,
  descripcion text,
  estado text not null default 'pendiente',
  solicitado_por uuid default auth.uid(),
  creado_en timestamptz not null default now(),
  aprobado_por uuid,
  aprobado_en timestamptz,
  motivo text,
  constraint proy_nombre_ck check (length(trim(nombre)) between 2 and 120),
  constraint proy_estado_ck check (estado in ('pendiente','aprobado','rechazado','cerrado'))
);
create unique index if not exists proyectos_nombre_uq on public.proyectos (lower(nombre));
alter table public.proyectos enable row level security;
drop policy if exists proy_leer on public.proyectos;
create policy proy_leer on public.proyectos for select to authenticated using (true);
grant select on public.proyectos to authenticated;

alter table public.requisiciones add column if not exists proyecto_id bigint references public.proyectos(id);
alter table public.requisiciones add column if not exists lugar_entrega text;
alter table public.requisiciones add column if not exists es_demo boolean not null default false;
create index if not exists req_proyecto_id_idx on public.requisiciones(proyecto_id);
alter table public.requisicion_items add column if not exists proyecto_id bigint references public.proyectos(id);
alter table public.requisicion_items add column if not exists proveedor_sugerido text;

create or replace function public.puede_aprobar_proyectos() returns boolean
language sql stable security definer set search_path = public as $$
  select exists (select 1 from public.usuarios_roles where user_id = auth.uid() and rol = 'admin')
      or exists (select 1 from public.perfiles where id = auth.uid() and rol = 'creador')
      or exists (select 1 from public.usuarios_roles where user_id = auth.uid() and rol = 'validador'
                 and coalesce(nivel_aprobacion, 1) >= coalesce(public.cfg('proy_nivel_aprueba'), 3))
$$;
grant execute on function public.puede_aprobar_proyectos() to authenticated;

-- los nombres que ya se usaban quedan como proyectos aprobados
insert into public.proyectos (nombre, estado, aprobado_en, motivo, solicitado_por)
select min(trim(proyecto)), 'aprobado', now(), 'Ya existía antes de la aprobación de proyectos', null
from public.requisiciones where proyecto is not null and length(trim(proyecto)) >= 2
group by lower(trim(proyecto))
on conflict do nothing;

-- Al pedir o cambiar el proyecto: tiene que estar aprobado. El nombre se copia a requisiciones.proyecto
create or replace function public.req_proyecto() returns trigger
language plpgsql security definer set search_path = public as $$
declare p public.proyectos; cambia_id boolean; cambia_txt boolean;
begin
  cambia_id := case when tg_op = 'INSERT' then new.proyecto_id is not null else new.proyecto_id is distinct from old.proyecto_id end;
  cambia_txt := case when tg_op = 'INSERT' then new.proyecto is not null else new.proyecto is distinct from old.proyecto end;
  if cambia_id then
    select * into p from public.proyectos where id = new.proyecto_id;
  elsif cambia_txt then
    if nullif(trim(new.proyecto), '') is null then new.proyecto_id := null; new.proyecto := null;
    else select * into p from public.proyectos where lower(nombre) = lower(regexp_replace(trim(new.proyecto), '\s+', ' ', 'g'));
      if not found then raise exception 'El proyecto «%» no existe: propóngalo para que lo aprueben', trim(new.proyecto); end if;
    end if;
  end if;
  if p.id is not null then
    if p.estado <> 'aprobado' and not public.via_flujo() then
      raise exception 'El proyecto «%» no está aprobado (%): no se puede pedir para él', p.nombre, p.estado;
    end if;
    new.proyecto_id := p.id; new.proyecto := p.nombre;
    if nullif(trim(new.lugar_entrega), '') is null then new.lugar_entrega := p.lugar_entrega; end if;
  end if;
  if tg_op = 'INSERT' and new.proyecto_id is null and not public.via_flujo()
     and coalesce(public.cfg('proyecto_obligatorio'), 0) = 1 then
    raise exception 'Elija el proyecto aprobado para el que pide';
  end if;
  return new;
end $$;
drop trigger if exists req_a_proyecto on public.requisiciones;
create trigger req_a_proyecto before insert or update of proyecto_id, proyecto on public.requisiciones
  for each row execute function public.req_proyecto();

create or replace function public.item_proyecto() returns trigger
language plpgsql security definer set search_path = public as $$
declare e text;
begin
  if new.proyecto_id is not null and (tg_op = 'INSERT' or new.proyecto_id is distinct from old.proyecto_id) and not public.via_flujo() then
    select estado into e from public.proyectos where id = new.proyecto_id;
    if e is distinct from 'aprobado' then raise exception 'El proyecto del ítem «%» no está aprobado', new.descripcion; end if;
  end if;
  return new;
end $$;
drop trigger if exists item_a_proyecto on public.requisicion_items;
create trigger item_a_proyecto before insert or update of proyecto_id on public.requisicion_items
  for each row execute function public.item_proyecto();

-- enlaza las requisiciones que ya tenían proyecto escrito
do $$ begin
  perform set_config('trazo.flujo', 'on', true);
  update public.requisiciones r set proyecto_id = p.id
  from public.proyectos p where r.proyecto_id is null and r.proyecto is not null and lower(trim(r.proyecto)) = lower(p.nombre);
end $$;

-- Proponer (cualquiera) o crear y editar (roles internos). Quien aprueba lo puede crear ya aprobado.
create or replace function public.guardar_proyecto(p_id bigint, p_nombre text, p_centro_costo text default null, p_cliente text default null,
                                                   p_empresa text default null, p_lugar text default null, p_descripcion text default null,
                                                   p_aprobar boolean default false)
returns bigint language plpgsql security definer set search_path = public as $$
declare n text := regexp_replace(trim(coalesce(p_nombre,'')), '\s+', ' ', 'g'); x public.proyectos; idp bigint; otro bigint;
begin
  if length(n) < 2 then raise exception 'Escriba el nombre del proyecto'; end if;
  select id into otro from public.proyectos where lower(nombre) = lower(n) and id is distinct from p_id;
  if otro is not null then raise exception 'Ya existe un proyecto llamado «%»', n; end if;
  if p_id is null then
    insert into public.proyectos (nombre, centro_costo, cliente, empresa, lugar_entrega, descripcion)
    values (n, nullif(trim(p_centro_costo),''), nullif(trim(p_cliente),''), nullif(trim(p_empresa),''), nullif(trim(p_lugar),''), nullif(trim(p_descripcion),''))
    returning id into idp;
  else
    select * into x from public.proyectos where id = p_id for update;
    if not found then raise exception 'Proyecto no encontrado'; end if;
    if not (public.es_interno() or (x.solicitado_por = auth.uid() and x.estado = 'pendiente')) then
      raise exception 'No puede editar este proyecto'; end if;
    if x.estado = 'aprobado' and not public.puede_aprobar_proyectos() and
       (nullif(trim(p_centro_costo),'') is distinct from x.centro_costo or n <> x.nombre) then
      raise exception 'El nombre y el centro de costo de un proyecto aprobado solo los cambia quien aprueba proyectos'; end if;
    update public.proyectos set nombre = n, centro_costo = nullif(trim(p_centro_costo),''), cliente = nullif(trim(p_cliente),''),
           empresa = nullif(trim(p_empresa),''), lugar_entrega = nullif(trim(p_lugar),''), descripcion = nullif(trim(p_descripcion),'')
    where id = p_id;
    -- el nombre se mantiene igual en las requisiciones
    if n <> x.nombre then
      perform set_config('trazo.flujo', 'on', true);
      update public.requisiciones set proyecto = n where proyecto_id = p_id;
    end if;
    idp := p_id;
  end if;
  if p_aprobar then perform public.aprobar_proyecto(idp, true, p_centro_costo, null); end if;
  return idp;
end $$;
grant execute on function public.guardar_proyecto(bigint, text, text, text, text, text, text, boolean) to authenticated;

create or replace function public.aprobar_proyecto(p_id bigint, p_aprobar boolean, p_centro_costo text default null, p_motivo text default null)
returns text language plpgsql security definer set search_path = public as $$
declare x public.proyectos; cc text := nullif(trim(coalesce(p_centro_costo,'')), ''); nuevo text;
begin
  if not public.puede_aprobar_proyectos() then raise exception 'Solo el administrador o Gerencia general (validador nivel %) aprueban proyectos', coalesce(public.cfg('proy_nivel_aprueba'),3)::int; end if;
  select * into x from public.proyectos where id = p_id for update;
  if not found then raise exception 'Proyecto no encontrado'; end if;
  cc := coalesce(cc, x.centro_costo);
  if p_aprobar and cc is null then raise exception 'Para aprobar el proyecto escriba su centro de costo'; end if;
  if not p_aprobar and length(trim(coalesce(p_motivo,''))) < 3 then raise exception 'Escriba el motivo'; end if;
  nuevo := case when p_aprobar then 'aprobado' when x.estado = 'aprobado' then 'cerrado' else 'rechazado' end;
  update public.proyectos set estado = nuevo, centro_costo = cc, aprobado_por = auth.uid(), aprobado_en = now(),
         motivo = coalesce(nullif(trim(p_motivo),''), case when p_aprobar then null else motivo end)
  where id = p_id;
  return nuevo;
end $$;
grant execute on function public.aprobar_proyecto(bigint, boolean, text, text) to authenticated;

-- Lista para elegir al pedir y para administrarlos
drop function if exists public.proyectos();
create or replace function public.proyectos()
returns table (id bigint, proyecto text, estado text, centro_costo text, cliente text, empresa text, lugar_entrega text,
               descripcion text, requisiciones int, abiertas int, valor numeric, solicitado_por uuid, creado_en timestamptz,
               aprobado_en timestamptz, motivo text)
language sql stable security definer set search_path = public as $$
  select p.id, p.nombre, p.estado, p.centro_costo, p.cliente, p.empresa, p.lugar_entrega, p.descripcion,
         count(r.id)::int, count(r.id) filter (where r.estado not in ('entregada','rechazada','anulada'))::int,
         case when public.es_interno() then sum(coalesce(r.valor_compra, 0)) end,
         p.solicitado_por, p.creado_en, p.aprobado_en, p.motivo
  from public.proyectos p left join public.requisiciones r on r.proyecto_id = p.id and not r.es_demo
  where p.estado = 'aprobado' or public.es_interno() or p.solicitado_por = auth.uid()
  group by p.id
  order by (p.estado = 'aprobado') desc, (p.estado = 'pendiente') desc, 10 desc, p.nombre $$;
grant execute on function public.proyectos() to authenticated;

-- Poner o cambiar el proyecto de una requisición (solo proyectos aprobados)
create or replace function public.asignar_proyecto(p_req bigint, p_proyecto text)
returns text language plpgsql security definer set search_path = public as $$
declare r public.requisiciones; p public.proyectos; nuevo text := nullif(regexp_replace(trim(coalesce(p_proyecto, '')), '\s+', ' ', 'g'), '');
begin
  select * into r from public.requisiciones where id = p_req for update;
  if not found then raise exception 'Requisición no encontrada'; end if;
  if not (public.es_interno() or (r.solicitante_id = auth.uid() and public.req_editable_por_solicitante(p_req))) then
    raise exception 'No puede cambiar el proyecto de esta requisición';
  end if;
  if nuevo is null then
    if coalesce(public.cfg('proyecto_obligatorio'), 0) = 1 then raise exception 'La requisición debe tener un proyecto aprobado'; end if;
  else
    select * into p from public.proyectos where lower(nombre) = lower(nuevo);
    if not found then raise exception 'El proyecto «%» no existe: propóngalo para que lo aprueben', nuevo; end if;
    if p.estado <> 'aprobado' then raise exception 'El proyecto «%» no está aprobado (%)', p.nombre, p.estado; end if;
    nuevo := p.nombre;
  end if;
  if r.proyecto is not distinct from nuevo then return nuevo; end if;
  update public.requisiciones set proyecto_id = p.id, proyecto = nuevo where id = p_req;
  insert into public.historial(requisicion_id, de_estado, a_estado, accion, usuario)
  values (p_req, r.estado, r.estado,
          case when nuevo is null then 'Proyecto quitado (era «' || r.proyecto || '»)'
               when r.proyecto is null then 'Proyecto: ' || nuevo
               else 'Proyecto cambiado de «' || r.proyecto || '» a «' || nuevo || '»' end, auth.uid());
  return nuevo;
end $$;
grant execute on function public.asignar_proyecto(bigint, text) to authenticated;

-- Proyecto de un ítem (Compras/roles internos, o el solicitante mientras puede editar)
create or replace function public.asignar_proyecto_item(p_item bigint, p_proyecto bigint)
returns void language plpgsql security definer set search_path = public as $$
declare i public.requisicion_items; r public.requisiciones; pn text;
begin
  select * into i from public.requisicion_items where id = p_item;
  if not found then raise exception 'Ítem no encontrado'; end if;
  select * into r from public.requisiciones where id = i.requisicion_id;
  if not (public.es_interno() or (r.solicitante_id = auth.uid() and public.req_editable_por_solicitante(r.id))) then
    raise exception 'No puede cambiar el proyecto de este ítem'; end if;
  if p_proyecto is not null then
    select nombre into pn from public.proyectos where id = p_proyecto and estado = 'aprobado';
    if pn is null then raise exception 'Ese proyecto no está aprobado'; end if;
  end if;
  perform set_config('trazo.flujo', 'on', true);   -- el ítem puede estar ya verificado
  update public.requisicion_items set proyecto_id = case when p_proyecto = r.proyecto_id then null else p_proyecto end where id = p_item;
  insert into public.historial(requisicion_id, de_estado, a_estado, accion, usuario)
  values (r.id, r.estado, r.estado, 'Ítem «' || i.descripcion || '» → proyecto ' || coalesce(pn, 'de la solicitud'), auth.uid());
end $$;
grant execute on function public.asignar_proyecto_item(bigint, bigint) to authenticated;

-- ------------------------------------------------------------------ BANDEJA (se recrea para incluir las columnas nuevas)
drop view if exists public.v_bandeja;
create view public.v_bandeja with (security_invoker = true) as
select r.*,
       case r.estado
         when 'solicitada' then 'almacen' when 'en_compras' then 'compras' when 'por_validar' then 'validador'
         when 'por_emitir_oc' then 'compras' when 'por_facturar' then 'facturacion' when 'por_recibir' then 'almacen'
         when 'por_entregar' then 'solicitante' when 'devuelta_solicitante' then 'solicitante' end as le_toca_a,
       (select count(*) from public.requisicion_items i where i.requisicion_id = r.id) as n_items,
       case when r.estado not in ('entregada','rechazada','anulada') and r.fecha_necesaria is not null
            then r.fecha_necesaria - current_date end as dias_para_fecha_necesaria,
       pr.razon_social as proveedor,
       coalesce(nullif(r.solicitante_externo, ''), pf.nombre) as solicitante_nombre,
       pf.email as solicitante_email,
       pj.centro_costo as proyecto_centro_costo, pj.estado as proyecto_estado
from public.requisiciones r
left join public.proveedores pr on pr.id = r.proveedor_id
left join public.perfiles pf on pf.id = r.solicitante_id
left join public.proyectos pj on pj.id = r.proyecto_id;
grant select on public.v_bandeja to authenticated;

-- Plazos reales: sin las requisiciones de ejemplo
create or replace function public.plazos_entrega()
returns table (plazo_compra numeric, plazo_bodega numeric, colchon_compra numeric, n_compras int)
language sql stable security definer set search_path = public as $$
  with d as (
    select extract(epoch from (entregada_en - creado_en)) / 86400.0 as dias, oc_numero is not null as compra
    from public.requisiciones
    where estado = 'entregada' and entregada_en is not null and v1_id is null and not es_demo
      and creado_en > now() - interval '180 days')
  select coalesce(round((percentile_cont(0.5) within group (order by dias) filter (where compra))::numeric, 1), 10),
         coalesce(round((percentile_cont(0.5) within group (order by dias) filter (where not compra))::numeric, 1), 2),
         greatest(2, coalesce(round((percentile_cont(0.8) within group (order by dias) filter (where compra)
                                   - percentile_cont(0.5) within group (order by dias) filter (where compra))::numeric, 1), 3)),
         (count(*) filter (where compra))::int
  from d $$;

-- ------------------------------------------------------------------ C) DEVOLVER A CUALQUIER PASO ANTERIOR
create or replace function public._orden_estado(e public.trazo_estado) returns int language sql immutable as $$
  select case e when 'solicitada' then 1 when 'en_compras' then 2 when 'por_validar' then 3 when 'por_emitir_oc' then 4
                when 'por_facturar' then 5 when 'por_recibir' then 6 when 'por_entregar' then 7 else null end $$;

create or replace function public.devolver(p_req bigint, p_destino public.trazo_estado, p_motivo text)
returns void language plpgsql security definer set search_path = public as $$
declare r public.requisiciones; rol_ok boolean; o int; d int; m record; s numeric; deshecho text[] := '{}';
begin
  if coalesce(trim(p_motivo),'') = '' then raise exception 'Escriba el motivo de la devolución'; end if;
  r := public._req_bloqueada(p_req);
  -- quién puede devolver: quien actúa en ese paso, Compras (coordina el proceso) o el administrador
  rol_ok := public.tiene_rol('admin') or case r.estado
    when 'solicitada'    then public.tiene_rol('almacen')
    when 'en_compras'    then public.tiene_rol('compras')
    when 'por_validar'   then public.tiene_rol('validador') or public.tiene_rol('compras')
    when 'por_emitir_oc' then public.tiene_rol('compras')
    when 'por_facturar'  then public.tiene_rol('facturacion') or public.tiene_rol('compras')
    when 'por_recibir'   then public.tiene_rol('almacen') or public.tiene_rol('compras')
    when 'por_entregar'  then public.tiene_rol('almacen')
    else false end;
  if not rol_ok then raise exception 'No le corresponde devolver esta requisición en el estado %', r.estado; end if;
  o := public._orden_estado(r.estado); d := public._orden_estado(p_destino);
  if p_destino = 'devuelta_solicitante' then
    if r.estado not in ('solicitada','en_compras','por_validar','por_emitir_oc') then
      raise exception 'Desde % ya no se devuelve al solicitante: devuélvala a un paso anterior', r.estado; end if;
  elsif o is null or d is null or d >= o then
    raise exception 'Desde % no se puede devolver a %', r.estado, p_destino;
  end if;
  if r.estado = 'por_entregar' and r.oc_numero is null and d is not null and d between 2 and 6 then
    raise exception 'Esta requisición salió completa de bodega (sin compra): solo se puede devolver a inventario'; end if;
  perform set_config('trazo.flujo', 'on', true);

  -- deshacer la recepción (lo recibido sale otra vez del kárdex)
  if r.estado = 'por_entregar' and p_destino <> 'devuelta_solicitante' and d <= 6 then
    for m in select item_id, producto_id, sum(cantidad) as neto, max(costo_unitario) as costo
             from public.movimientos_inventario where requisicion_id = p_req and tipo in ('entrada_compra','ajuste')
             group by item_id, producto_id having sum(cantidad) > 0 loop
      select saldo into s from public.v_existencias where producto_id = m.producto_id;
      if coalesce(s, 0) < m.neto then raise exception 'Lo recibido de esta requisición ya salió de bodega: no se puede deshacer la recepción'; end if;
      insert into public.movimientos_inventario (producto_id, tipo, cantidad, costo_unitario, requisicion_id, item_id, nota)
      values (m.producto_id, 'ajuste', -m.neto, m.costo, p_req, m.item_id, 'Reversa de recepción: REQ ' || r.numero || ' devuelta');
    end loop;
    delete from public.garantias g where g.requisicion_id = p_req
      and not exists (select 1 from public.reclamos_garantia c where c.garantia_id = g.id);
    delete from public.recepciones where requisicion_id = p_req;
    deshecho := array_append(deshecho, ('recepción')::text);
  end if;
  if d is not null and d <= 5 and r.factura_numero is not null then
    update public.requisiciones set factura_numero = null, factura_fecha = null, factura_valor = null where id = p_req;
    deshecho := array_append(deshecho, (('factura ' || r.factura_numero))::text);
  end if;
  if d is not null and d <= 4 and r.oc_numero is not null then
    update public.requisiciones set proveedor_id = null, oc_numero = null, oc_fecha = null, fecha_compromiso = null where id = p_req;
    deshecho := array_append(deshecho, (('OC ' || r.oc_numero))::text);
  end if;
  -- volver a inventario: lo que salió de bodega para esta requisición regresa y Almacén verifica de nuevo
  if p_destino = 'solicitada' then
    for m in select item_id, producto_id, sum(cantidad) as neto, max(costo_unitario) as costo
             from public.movimientos_inventario where requisicion_id = p_req and tipo in ('salida_despacho','devolucion')
             group by item_id, producto_id having sum(cantidad) < 0 loop
      insert into public.movimientos_inventario (producto_id, tipo, cantidad, costo_unitario, requisicion_id, item_id, nota)
      values (m.producto_id, 'devolucion', -m.neto, m.costo, p_req, m.item_id, 'Reintegro: REQ ' || r.numero || ' devuelta a inventario');
      deshecho := array_append(deshecho, ('despacho de bodega')::text);
    end loop;
    update public.requisicion_items set cant_inventario = null, cant_compra = null where requisicion_id = p_req;
  end if;
  if p_destino = 'devuelta_solicitante' then
    update public.requisiciones set estado_retorno = r.estado where id = p_req;
  end if;
  perform public._mover(p_req, r.estado, p_destino,
    case when p_destino = 'devuelta_solicitante' then 'Devuelta para corrección' else 'Devuelta a un paso anterior' end
    || case when cardinality(deshecho) > 0 then ' (se deshizo: ' || array_to_string(array(select distinct unnest(deshecho)), ', ') || ')' else '' end,
    p_motivo);
end $$;
grant execute on function public.devolver(bigint, public.trazo_estado, text) to authenticated;

select (select count(*) from public.proyectos) as proyectos,
       (select count(*) from public.requisiciones where proyecto_id is not null) as requisiciones_con_proyecto;
