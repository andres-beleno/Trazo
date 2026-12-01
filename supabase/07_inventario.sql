-- TRAZO v2 · 07 · Inventario en tiempo real
-- Salidas directas, compras directas, lotes con vencimiento (sale primero lo que vence primero),
-- punto de reorden con stock de seguridad, carga masiva y avisos en tiempo real.
-- Se puede ejecutar varias veces sin dañar nada.

-- ------------------------------------------------------------------ PARÁMETROS
insert into public.config_trazo (clave, valor, descripcion) values
 ('inv_z', 1.65, 'Factor z del stock de seguridad (1,65 = 95 % de nivel de servicio)'),
 ('inv_lead_dias', 5, 'Días que tarda una compra en llegar, si el producto no tiene el suyo'),
 ('inv_cobertura_dias', 30, 'Días de consumo que cubre la cantidad sugerida de reposición'),
 ('inv_semanas', 12, 'Semanas de historia para calcular el consumo'),
 ('inv_alerta_vence', 30, 'Días antes del vencimiento para avisar')
on conflict (clave) do nothing;

-- ------------------------------------------------------------------ PRODUCTOS Y LOTES
alter table public.productos add column if not exists codigo_barras text;
alter table public.productos add column if not exists lead_time_dias smallint check (lead_time_dias between 0 and 365);
alter table public.productos add column if not exists maneja_lotes boolean not null default false;
create unique index if not exists productos_barras_uq on public.productos (codigo_barras) where codigo_barras is not null;
update public.productos set maneja_lotes = true where es_quimico and not maneja_lotes;

create table if not exists public.lotes (
  id bigint generated always as identity primary key,
  producto_id bigint not null references public.productos(id),
  codigo text not null,
  vence date,
  creado_en timestamptz not null default now(),
  unique (producto_id, codigo)
);
alter table public.lotes enable row level security;
drop policy if exists lotes_leer on public.lotes;
create policy lotes_leer on public.lotes for select to authenticated using (true);

-- ------------------------------------------------------------------ MOVIMIENTOS: tipos y datos nuevos
alter table public.movimientos_inventario add column if not exists lote_id bigint references public.lotes(id);
alter table public.movimientos_inventario add column if not exists proveedor_id bigint references public.proveedores(id);
alter table public.movimientos_inventario add column if not exists factura_numero text;
alter table public.movimientos_inventario add column if not exists recibe text;
alter table public.movimientos_inventario add column if not exists centro_costo text;
create index if not exists mov_lote_idx on public.movimientos_inventario(lote_id) where lote_id is not null;

do $$
declare c record;
begin
  for c in select conname from pg_constraint
           where conrelid = 'public.movimientos_inventario'::regclass and contype = 'c'
             and pg_get_constraintdef(oid) ilike '%tipo%' loop
    execute format('alter table public.movimientos_inventario drop constraint %I', c.conname);
  end loop;
end $$;
alter table public.movimientos_inventario add constraint mov_tipo_ck check (tipo in
  ('entrada_inicial','entrada_compra','compra_directa','devolucion','salida_despacho','salida_directa','baja','ajuste'));
alter table public.movimientos_inventario add constraint mov_signo_ck check (
     (tipo in ('entrada_inicial','entrada_compra','compra_directa','devolucion') and cantidad > 0)
  or (tipo in ('salida_despacho','salida_directa','baja') and cantidad < 0)
  or  tipo = 'ajuste');

-- Saldo por lote
create or replace view public.v_lotes with (security_invoker = true) as
select l.id as lote_id, l.producto_id, p.codigo as producto_codigo, p.nombre as producto, p.unidad, l.codigo as lote, l.vence,
       coalesce(sum(m.cantidad), 0) as saldo,
       case when l.vence is null then null else l.vence - current_date end as dias_para_vencer,
       case when l.vence is null then 'sin_fecha'
            when l.vence < current_date then 'vencido'
            when l.vence - current_date <= public.cfg('inv_alerta_vence') then 'por_vencer'
            else 'vigente' end as estado
from public.lotes l join public.productos p on p.id = l.producto_id
left join public.movimientos_inventario m on m.lote_id = l.id
group by l.id, p.codigo, p.nombre, p.unidad;

-- Salidas sin lote indicado: se toman de los lotes que vencen primero (FEFO).
-- No aplica a la entrega de lo recién comprado para una requisición (esas unidades no estaban en bodega).
create or replace function public.asignar_lotes_fefo() returns trigger
language plpgsql security definer set search_path = public as $$
declare l record; resto numeric; toma numeric;
begin
  if new.cantidad >= 0 or new.lote_id is not null then return new; end if;
  if new.tipo = 'salida_despacho' and not new.evita_compra then return new; end if;
  resto := -new.cantidad;
  for l in select v.lote_id, v.saldo from public.v_lotes v
           where v.producto_id = new.producto_id and v.saldo > 0
           order by v.vence nulls last, v.lote_id loop
    toma := least(resto, l.saldo);
    resto := resto - toma;
    if resto = 0 then
      new.lote_id := l.lote_id; new.cantidad := -toma; return new;
    end if;
    insert into public.movimientos_inventario (producto_id, tipo, cantidad, costo_unitario, evita_compra, requisicion_id, item_id,
                                               usuario, fecha, nota, lote_id, proveedor_id, factura_numero, recibe, centro_costo)
    values (new.producto_id, new.tipo, -toma, new.costo_unitario, new.evita_compra, new.requisicion_id, new.item_id,
            new.usuario, new.fecha, new.nota, l.lote_id, new.proveedor_id, new.factura_numero, new.recibe, new.centro_costo);
  end loop;
  new.cantidad := -resto;   -- lo que no alcanzó a salir de un lote sale de las existencias sin lote
  return new;
end $$;
drop trigger if exists trg_fefo on public.movimientos_inventario;
create trigger trg_fefo before insert on public.movimientos_inventario
  for each row execute function public.asignar_lotes_fefo();

-- Al anular, el reintegro vuelve al mismo lote de donde salió.
create or replace function public.anular(p_req bigint, p_motivo text)
returns void language plpgsql security definer set search_path = public as $$
declare r public.requisiciones; m record;
begin
  if coalesce(trim(p_motivo),'') = '' then raise exception 'Escriba el motivo'; end if;
  r := public._req_bloqueada(p_req);
  if not (
       (r.solicitante_id = auth.uid() and (r.estado = 'solicitada'
          or (r.estado = 'devuelta_solicitante' and coalesce(r.estado_retorno,'solicitada') = 'solicitada')))
    or (public.tiene_rol('compras') and r.estado in ('solicitada','en_compras','por_validar','por_emitir_oc','devuelta_solicitante'))
  ) then raise exception 'No se puede anular en el estado % con su rol', r.estado; end if;
  perform set_config('trazo.flujo', 'on', true);
  for m in select * from public.movimientos_inventario where requisicion_id = p_req and tipo = 'salida_despacho' loop
    insert into public.movimientos_inventario (producto_id, tipo, cantidad, costo_unitario, requisicion_id, item_id, nota, lote_id)
    values (m.producto_id, 'devolucion', -m.cantidad, m.costo_unitario, p_req, m.item_id, 'Reintegro por anulación REQ ' || r.numero, m.lote_id);
  end loop;
  perform public._mover(p_req, r.estado, 'anulada', 'Anulada', p_motivo);
end $$;

-- ------------------------------------------------------------------ EXISTENCIAS (se agregan columnas al final)
create or replace view public.v_existencias with (security_invoker = true) as
with e as (
  select producto_id,
         sum(cantidad) as saldo,
         sum(cantidad * costo_unitario) filter (where cantidad > 0 and costo_unitario is not null)
           / nullif(sum(cantidad) filter (where cantidad > 0 and costo_unitario is not null), 0) as costo_promedio,
         max(fecha) as ultimo_movimiento
  from public.movimientos_inventario group by producto_id)
select p.id as producto_id, p.codigo, p.nombre, p.unidad, p.categoria, p.es_quimico, p.ubicacion,
       p.stock_minimo,
       coalesce(e.saldo, 0) as saldo,
       round(coalesce(e.costo_promedio, 0)) as costo_promedio,
       round(coalesce(e.saldo, 0) * coalesce(e.costo_promedio, 0)) as valor_inventario,
       coalesce(e.saldo, 0) <= p.stock_minimo as bajo_minimo,
       e.ultimo_movimiento,
       (current_date - e.ultimo_movimiento::date) as dias_sin_movimiento,
       p.codigo_barras, p.lead_time_dias, p.maneja_lotes
from public.productos p left join e on e.producto_id = p.id
where p.activo;

-- ------------------------------------------------------------------ PUNTO DE REORDEN Y STOCK DE SEGURIDAD
-- Consumo semanal de las últimas N semanas (salidas por despacho y entregas directas; no cuenta bajas).
--   d = consumo diario promedio;  sigma_d = desviación del consumo diario (desde la semanal: sigma_sem / raíz de 7)
--   SS = z * sigma_d * raíz(L);   ROP = d * L + SS;   el punto que manda es el mayor entre ROP y el stock mínimo.
--   Cantidad sugerida = punto + d * cobertura - saldo (si es positiva).
create or replace view public.v_reorden with (security_invoker = true) as
with sem as (
  select generate_series(date_trunc('week', now()) - (public.cfg('inv_semanas')::int - 1) * interval '1 week',
                         date_trunc('week', now()), interval '1 week')::date as semana),
c as (
  select producto_id, date_trunc('week', fecha)::date as semana, sum(-cantidad) as q
  from public.movimientos_inventario
  where tipo in ('salida_despacho','salida_directa') and cantidad < 0
    and fecha >= date_trunc('week', now()) - (public.cfg('inv_semanas')::int - 1) * interval '1 week'
  group by 1, 2),
g as (
  select p.id as producto_id, s.semana, coalesce(c.q, 0) as q
  from public.productos p cross join sem s
  left join c on c.producto_id = p.id and c.semana = s.semana
  where p.activo),
est as (
  select producto_id, avg(q) as media_sem, coalesce(stddev_samp(q), 0) as sd_sem,
         count(*) filter (where q > 0) as semanas_con_consumo
  from g group by producto_id),
calc as (
  select v.*, est.media_sem, est.semanas_con_consumo,
         coalesce(v.lead_time_dias, public.cfg('inv_lead_dias'))::numeric as lead,
         est.media_sem / 7 as d, est.sd_sem / sqrt(7::numeric) as sd_d
  from public.v_existencias v join est on est.producto_id = v.producto_id)
select producto_id, codigo, nombre, unidad, categoria, ubicacion, saldo, stock_minimo, costo_promedio,
       round(media_sem, 2) as consumo_semanal, semanas_con_consumo, lead as lead_time,
       round(public.cfg('inv_z') * sd_d * sqrt(lead), 2) as stock_seguridad,
       round(d * lead + public.cfg('inv_z') * sd_d * sqrt(lead), 2) as punto_reorden,
       greatest(round(d * lead + public.cfg('inv_z') * sd_d * sqrt(lead), 2), stock_minimo) as punto_efectivo,
       semanas_con_consumo >= 3 as con_historia,
       case when d > 0 then round(saldo / d) end as dias_de_cobertura,
       ceil(greatest(greatest(d * lead + public.cfg('inv_z') * sd_d * sqrt(lead), stock_minimo)
                     + d * public.cfg('inv_cobertura_dias') - saldo, 0)) as sugerido,
       saldo <= greatest(round(d * lead + public.cfg('inv_z') * sd_d * sqrt(lead), 2), stock_minimo)
         and greatest(round(d * lead + public.cfg('inv_z') * sd_d * sqrt(lead), 2), stock_minimo) > 0 as reponer
from calc;

-- ------------------------------------------------------------------ REGISTRAR UN MOVIMIENTO (Almacén)
-- p = {"producto":1, "tipo":"salida_directa", "cantidad":2, "costo":null, "nota":"", "lote":"L-001", "vence":"2027-01-31",
--      "lote_id":null, "proveedor":null, "factura":"", "recibe":"Juan Pérez", "centro":"WCU 322"}
-- Tipos: entrada_inicial, compra_directa, devolucion (entran); salida_directa, baja (salen); ajuste (cantidad con signo).
create or replace function public.mover_inventario(p jsonb)
returns jsonb language plpgsql security definer set search_path = public as $$
declare prod public.productos; t text := p->>'tipo'; cant numeric := (p->>'cantidad')::numeric;
        saldo numeric; lsaldo numeric; lid bigint := nullif(p->>'lote_id','')::bigint; signo int;
        nota text := nullif(trim(p->>'nota'),''); lote text := nullif(trim(p->>'lote'),''); vence date := nullif(p->>'vence','')::date;
        costo numeric := nullif(p->>'costo','')::numeric;
begin
  if not public.tiene_rol('almacen') then raise exception 'Solo Almacén registra movimientos de bodega'; end if;
  if t not in ('entrada_inicial','compra_directa','devolucion','salida_directa','baja','ajuste') then
    raise exception 'Tipo de movimiento no válido: %', t; end if;
  if cant is null or cant = 0 then raise exception 'Escriba la cantidad'; end if;
  if t <> 'ajuste' and cant < 0 then raise exception 'La cantidad debe ser positiva'; end if;
  select * into prod from public.productos where id = (p->>'producto')::bigint and activo for update;
  if not found then raise exception 'Producto no encontrado'; end if;
  signo := case when t in ('salida_directa','baja') then -1 else 1 end;
  cant := cant * signo;
  select v.saldo into saldo from public.v_existencias v where v.producto_id = prod.id;
  saldo := coalesce(saldo, 0);
  if saldo + cant < 0 then raise exception 'Solo hay % % de «%» en bodega', saldo, prod.unidad, prod.nombre; end if;

  if t = 'compra_directa' then
    if costo is null or costo <= 0 then raise exception 'Escriba el costo unitario de la compra'; end if;
    if nullif(trim(p->>'factura'),'') is null and nullif(p->>'proveedor','') is null then
      raise exception 'Indique el proveedor o el número de factura de la compra'; end if;
  end if;
  if t = 'salida_directa' and (nullif(trim(p->>'recibe'),'') is null or nullif(trim(p->>'centro'),'') is null) then
    raise exception 'Indique quién recibe y para qué equipo o centro de costo'; end if;
  if t in ('baja','ajuste') and nota is null then raise exception 'Explique el motivo (ej. vencido, dañado, conteo físico)'; end if;

  -- lotes
  if cant > 0 and t in ('entrada_inicial','compra_directa') and prod.maneja_lotes and (lote is null or vence is null) then
    raise exception '«%» se controla por lote: escriba el lote y la fecha de vencimiento', prod.nombre; end if;
  if cant > 0 and lote is not null then
    insert into public.lotes (producto_id, codigo, vence) values (prod.id, lote, vence)
    on conflict (producto_id, codigo) do update set vence = coalesce(excluded.vence, public.lotes.vence)
    returning id into lid;
  end if;
  if cant < 0 and lid is not null then
    select v.saldo into lsaldo from public.v_lotes v where v.lote_id = lid and v.producto_id = prod.id;
    if lsaldo is null then raise exception 'El lote no corresponde a este producto'; end if;
    if lsaldo + cant < 0 then raise exception 'El lote solo tiene %', lsaldo; end if;
  end if;

  insert into public.movimientos_inventario (producto_id, tipo, cantidad, costo_unitario, nota, lote_id, proveedor_id,
                                             factura_numero, recibe, centro_costo)
  values (prod.id, t, cant, case when cant > 0 then costo end, nota, lid, nullif(p->>'proveedor','')::bigint,
          nullif(trim(p->>'factura'),''), nullif(trim(p->>'recibe'),''), nullif(trim(p->>'centro'),''));
  return jsonb_build_object('saldo', saldo + cant);
end $$;

-- ------------------------------------------------------------------ CARGA MASIVA (Almacén)
-- p_filas = [{"codigo":"FIL-001","nombre":"...","unidad":"Unidad","categoria":"","ubicacion":"","stock_minimo":2,
--             "es_quimico":false,"lead_time_dias":5,"codigo_barras":"","saldo_inicial":10,"costo_unitario":25000,
--             "lote":"","vence":null}, ...]
-- Crea o actualiza el producto por su código. El saldo inicial solo se carga si el producto aún no tiene movimientos.
create or replace function public.importar_productos(p_filas jsonb)
returns jsonb language plpgsql security definer set search_path = public as $$
declare f jsonb; pid bigint; nuevo boolean; creados int := 0; actualizados int := 0; con_saldo int := 0;
        omitidos jsonb := '[]'; lid bigint; quim boolean; s numeric;
begin
  if not public.tiene_rol('almacen') then raise exception 'Solo Almacén puede cargar el inventario'; end if;
  for f in select * from jsonb_array_elements(p_filas) loop
    if nullif(trim(f->>'codigo'),'') is null or nullif(trim(f->>'nombre'),'') is null then
      omitidos := omitidos || jsonb_build_object('codigo', f->>'codigo', 'motivo', 'Falta código o nombre'); continue; end if;
    quim := coalesce((f->>'es_quimico')::boolean, false);
    insert into public.productos as p (codigo, nombre, unidad, categoria, ubicacion, stock_minimo, es_quimico, lead_time_dias, codigo_barras, maneja_lotes)
    values (upper(trim(f->>'codigo')), trim(f->>'nombre'), coalesce(nullif(trim(f->>'unidad'),''), 'Unidad'), nullif(trim(f->>'categoria'),''),
            nullif(trim(f->>'ubicacion'),''), coalesce(nullif(f->>'stock_minimo','')::numeric, 0), quim,
            nullif(f->>'lead_time_dias','')::smallint, nullif(trim(f->>'codigo_barras'),''),
            quim or nullif(trim(f->>'lote'),'') is not null)
    on conflict (codigo) do update set
      nombre = excluded.nombre, unidad = excluded.unidad,
      categoria = coalesce(excluded.categoria, p.categoria), ubicacion = coalesce(excluded.ubicacion, p.ubicacion),
      stock_minimo = excluded.stock_minimo, es_quimico = excluded.es_quimico,
      lead_time_dias = coalesce(excluded.lead_time_dias, p.lead_time_dias),
      codigo_barras = coalesce(excluded.codigo_barras, p.codigo_barras),
      maneja_lotes = p.maneja_lotes or excluded.maneja_lotes, activo = true
    returning id, (xmax = 0) into pid, nuevo;
    if nuevo then creados := creados + 1; else actualizados := actualizados + 1; end if;
    s := nullif(f->>'saldo_inicial','')::numeric;
    if coalesce(s, 0) > 0 then
      if exists (select 1 from public.movimientos_inventario where producto_id = pid) then
        omitidos := omitidos || jsonb_build_object('codigo', f->>'codigo', 'motivo', 'Ya tenía movimientos: el saldo no se cargó (use un ajuste)');
      else
        lid := null;
        if nullif(trim(f->>'lote'),'') is not null then
          insert into public.lotes (producto_id, codigo, vence) values (pid, trim(f->>'lote'), nullif(f->>'vence','')::date)
          on conflict (producto_id, codigo) do update set vence = coalesce(excluded.vence, public.lotes.vence) returning id into lid;
        end if;
        insert into public.movimientos_inventario (producto_id, tipo, cantidad, costo_unitario, nota, lote_id)
        values (pid, 'entrada_inicial', s, nullif(f->>'costo_unitario','')::numeric, 'Carga masiva desde Excel', lid);
        con_saldo := con_saldo + 1;
      end if;
    end if;
  end loop;
  return jsonb_build_object('creados', creados, 'actualizados', actualizados, 'con_saldo', con_saldo, 'omitidos', omitidos);
end $$;

revoke all on function public.mover_inventario(jsonb) from public, anon;
revoke all on function public.importar_productos(jsonb) from public, anon;
revoke all on function public.asignar_lotes_fefo() from public, anon, authenticated;
grant execute on function public.mover_inventario(jsonb) to authenticated;
grant execute on function public.importar_productos(jsonb) to authenticated;

-- ------------------------------------------------------------------ TIEMPO REAL
-- Cada movimiento o producto nuevo llega al instante a las pantallas abiertas.
do $$
begin
  if exists (select 1 from pg_publication where pubname = 'supabase_realtime') then
    if not exists (select 1 from pg_publication_tables where pubname = 'supabase_realtime' and tablename = 'movimientos_inventario') then
      execute 'alter publication supabase_realtime add table public.movimientos_inventario';
    end if;
    if not exists (select 1 from pg_publication_tables where pubname = 'supabase_realtime' and tablename = 'productos') then
      execute 'alter publication supabase_realtime add table public.productos';
    end if;
  end if;
end $$;

select (select count(*) from public.productos where activo) as productos,
       (select count(*) from public.productos where maneja_lotes) as con_lotes,
       (select count(*) from public.v_reorden where reponer) as por_reponer;
