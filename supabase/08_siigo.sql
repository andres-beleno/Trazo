-- =====================================================================
-- Trazo v2 · 08 · La orden de compra se hace en SIIGO
-- Masser elabora las OC en SIIGO Nube. Trazo no crea la OC: da a Compras
-- los datos listos para pasarlos a SIIGO y guarda el número de OC que
-- asigna SIIGO y el PDF, para que la trazabilidad del RUC quede completa.
-- Se puede correr más de una vez.
-- =====================================================================

-- 1) Nuevo tipo de archivo: el PDF de la OC de SIIGO (lo sube Compras)
alter table public.adjuntos drop constraint if exists adjuntos_tipo_check;
alter table public.adjuntos add constraint adjuntos_tipo_check
  check (tipo in ('foto_producto','cotizacion','orden_compra','factura','fds','soporte_recepcion','otro'));

drop policy if exists adj_subir on public.adjuntos;
create policy adj_subir on public.adjuntos for insert to authenticated with check (
  public.puede_ver_req(requisicion_id) and case tipo
    when 'foto_producto' then public.req_editable_por_solicitante(requisicion_id) or public.tiene_rol('compras')
    when 'cotizacion' then public.tiene_rol('compras')
    when 'orden_compra' then public.tiene_rol('compras')
    when 'factura' then public.tiene_rol('facturacion')
    when 'fds' then public.tiene_rol('almacen') or public.tiene_rol('compras')
    when 'soporte_recepcion' then public.tiene_rol('almacen')
    else true end);

-- 2) Registrar la OC hecha en SIIGO (misma firma que antes: la app no cambia de llamada)
create or replace function public.emitir_oc(p_req bigint, p_proveedor bigint, p_oc text, p_fecha_oc date,
                                            p_fecha_compromiso date, p_comentario text default null)
returns void language plpgsql security definer set search_path = public as $$
declare r public.requisiciones; est text; pts numeric; oc text := upper(trim(coalesce(p_oc,''))); otra text;
begin
  if not public.tiene_rol('compras') then raise exception 'Solo Compras'; end if;
  r := public._req_bloqueada(p_req);
  if r.estado <> 'por_emitir_oc' then raise exception 'No está lista para OC (estado: %)', r.estado; end if;
  if oc = '' or p_fecha_oc is null or p_fecha_compromiso is null then
    raise exception 'Escriba el número de la OC de SIIGO, su fecha y la fecha de entrega comprometida'; end if;
  if p_fecha_oc > current_date then raise exception 'La fecha de la OC no puede ser futura'; end if;
  if p_fecha_compromiso < p_fecha_oc then raise exception 'La entrega comprometida no puede ser antes de la OC'; end if;
  select estado, puntaje into est, pts from public.v_ranking_proveedores where proveedor_id = p_proveedor;
  if est is null then raise exception 'Proveedor no encontrado o inactivo'; end if;
  if est in ('no_apto','sin_evaluar') then
    raise exception 'Proveedor %: no se le pueden emitir OC hasta evaluarlo y que sea apto o condicionado', replace(est,'_',' ');
  end if;
  -- Una OC de SIIGO puede cubrir varias requisiciones, pero siempre de un mismo proveedor
  select pr.razon_social into otra from public.requisiciones x join public.proveedores pr on pr.id = x.proveedor_id
   where upper(trim(x.oc_numero)) = oc and x.proveedor_id <> p_proveedor and x.id <> p_req limit 1;
  if otra is not null then
    raise exception 'La OC % ya está registrada con otro proveedor (%). Revise el número en SIIGO.', oc, otra; end if;
  perform set_config('trazo.flujo', 'on', true);
  update public.requisiciones set proveedor_id = p_proveedor, oc_numero = oc, oc_fecha = p_fecha_oc,
         fecha_compromiso = p_fecha_compromiso where id = p_req;
  perform public._mover(p_req, r.estado, 'por_facturar',
    'OC ' || oc || ' registrada (SIIGO) · proveedor ' || replace(est,'_',' ') || ' (' || coalesce(pts::text,'—') || '/100)', p_comentario);
end $$;

select 'ok' as resultado,
       (select count(*) from public.requisiciones where oc_numero is not null) as requisiciones_con_oc;
