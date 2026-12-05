-- =====================================================================
-- Trazo v2 · 10 · Requisiciones reales (Control_Requisiciones_2.xlsx)
-- Reemplaza las requisiciones de la base (las migradas de la v1 y las de prueba)
-- por las del Excel de Compras. Antes de borrar guarda un respaldo completo en
-- tablas respaldo_*_20261205 (sin acceso desde la app), por si hay que volver atrás.
-- No toca productos, inventario, proveedores ni usuarios.
-- REQ-2026-068 no se carga: es la misma REQ-2026-001 repetida (misma fecha, solicitante e ítems).
-- =====================================================================
begin;

-- 1) Respaldo (solo la primera vez)
create table if not exists public.respaldo_requisiciones_20261205 as table public.requisiciones;
create table if not exists public.respaldo_items_20261205 as table public.requisicion_items;
create table if not exists public.respaldo_historial_20261205 as table public.historial;
create table if not exists public.respaldo_cotizaciones_20261205 as table public.cotizaciones;
create table if not exists public.respaldo_recepciones_20261205 as table public.recepciones;
create table if not exists public.respaldo_adjuntos_20261205 as table public.adjuntos;
alter table public.respaldo_requisiciones_20261205 enable row level security;
alter table public.respaldo_items_20261205 enable row level security;
alter table public.respaldo_historial_20261205 enable row level security;
alter table public.respaldo_cotizaciones_20261205 enable row level security;
alter table public.respaldo_recepciones_20261205 enable row level security;
alter table public.respaldo_adjuntos_20261205 enable row level security;

-- 2) Borrar las requisiciones actuales (ítems, historial, cotizaciones, recepciones y adjuntos se borran en cascada).
--    Los movimientos del kárdex se conservan; solo pierden el enlace a la requisición borrada.
--    (trazo.flujo = on: las reglas que protegen ítems ya verificados no aplican a esta carga)
select set_config('trazo.flujo', 'on', true);
update public.movimientos_inventario set requisicion_id = null, item_id = null where requisicion_id is not null;
delete from public.requisiciones;

-- 3) Cargar las del Excel
do $$
declare uid uuid; rid bigint;
begin
  select p.id into uid from public.perfiles p where lower(p.email) = 'compras@massersolutions.com';
  if uid is null then select user_id into uid from public.usuarios_roles where rol = 'admin' limit 1; end if;
  if uid is null then raise exception 'No hay un usuario administrador para registrar las requisiciones'; end if;

  -- REQ-2026-001 · Granel · Stanlyn Perez Gutierrez
  insert into public.requisiciones(numero, solicitante_id, solicitante_externo, v1_id, empresa, area, centro_costo, tipo, descripcion, justificacion,
                                   proveedor_sugerido, fecha_solicitud, fecha_necesaria, io, ssta, estado, creado_en)
  values (1, uid, 'Stanlyn Perez Gutierrez', 'REQ-2026-001', 'Masser Solutions', 'Operaciones Marítimas (Granel)', 'Granel Massersolutions', 'Bien', 'Cepillos de calle y mangos metálicos para barrer muelle y bodega de buque',
          null, 'Almacen FULLER Barranquilla', '2026-10-26', '2026-11-01', 1, 1, 'solicitada', '2026-10-26'::timestamptz + interval '8 hours')
  returning id into rid;
  insert into public.requisicion_items(requisicion_id, descripcion, cantidad, unidad, especificacion, precio_estimado, es_quimico) values
    (rid, 'Cepillo de calle 1601 con mango metálico de 150 cms', 4, 'Unidad', 'Cepillo Marca Fuller de calle, ref. 1601 con mango metalico para barrer muelle', 40850, false),
    (rid, 'Cepillo de calle 3624 con mango metálico de 150cms', 3, 'Unidad', 'Cepillo Marca Fuller de calle, ref. 3624 con mango metalico para barrer bodega de buque', 56450, false),
    (rid, 'Mango metálico 817 de 150cm', 6, 'Unidad', 'Mangos metálicos con recubrimiento plastico y agarre antideslizante', 11400, false);
  insert into public.historial(requisicion_id, de_estado, a_estado, accion, comentario, usuario)
  values (rid, null, 'solicitada', 'Cargada desde el Excel de Compras (Control_Requisiciones_2.xlsx) como REQ-2026-001 · pendiente, sin OC',
          'No venía en el Excel: impacto operativo y SSTA (se dejó 1 programado y SSTA 1).', uid);

  -- REQ-2026-002 · TRAILERS SMITCO · Sirey Caballero / Mauricio R
  insert into public.requisiciones(numero, solicitante_id, solicitante_externo, v1_id, empresa, area, centro_costo, tipo, descripcion, justificacion,
                                   proveedor_sugerido, fecha_solicitud, fecha_necesaria, io, ssta, estado, creado_en)
  values (2, uid, 'Sirey Caballero / Mauricio R', 'REQ-2026-002', 'Masser Solutions', 'Mantenimiento', 'TRAILERS SMITCO', 'Bien', 'Materiales para trailers Smitco: perfiles, láminas, discos, pintura y manguera de frenos',
          null, null, '2026-10-27', null, 1, 2, 'solicitada', '2026-10-27'::timestamptz + interval '8 hours')
  returning id into rid;
  insert into public.requisicion_items(requisicion_id, descripcion, cantidad, unidad, especificacion, precio_estimado, es_quimico) values
    (rid, 'ANGULOS ESP. 1/4" X 2 " X 6000 MM', 3, 'Unidad', null, null, false),
    (rid, 'TUBERIA CUADRADA 2.5 X 100 X 100 X 6000 MM', 1, 'Unidad', null, null, false),
    (rid, 'TUBERIA DIA. 1 1/2" X SCH 40 CON CONSTURA X 6000 MM', 3, 'Unidad', null, null, false),
    (rid, 'LAMINA A-36 ESP. 3/16" x 6 X 20 PIE', 1, 'Unidad', 'puentes', null, false),
    (rid, 'LAMINA A-36 ESP. 3/16" x 4 X 8 PIE', 1, 'Unidad', 'puentes', null, false),
    (rid, 'LAMINA 3/8" 6 x 20 PIE SERIA 1 SOLA', 1, 'Unidad', 'tornamesa', null, false),
    (rid, 'KIT DE TINTAN PENETRANTE REVELADOR Y PENETRANTE', 1, 'Par', 'Cantidad no indicada en el Excel: confirmar.', null, true),
    (rid, 'PINTURA NEGRA ESMALTE PINTULAN', 1, 'Galón', 'Cantidad no indicada en el Excel: confirmar.', null, true),
    (rid, 'THINER', 1, 'Galón', 'Cantidad no indicada en el Excel: confirmar.', null, true),
    (rid, 'DISCO DE CORTE DE 7"', 1, 'Unidad', 'Cantidad no indicada en el Excel: confirmar.', null, false),
    (rid, 'DISCO DE PULIR DE 7"', 1, 'Unidad', 'Cantidad no indicada en el Excel: confirmar.', null, false),
    (rid, 'DISCO DE CORTE DE 4"', 1, 'Unidad', 'Cantidad no indicada en el Excel: confirmar.', null, false),
    (rid, 'DISCO DE PULIR DE 4"', 1, 'Unidad', 'Cantidad no indicada en el Excel: confirmar.', null, false),
    (rid, 'TROQUES DE DISCO FW', 1, 'Unidad', 'Cantidad no indicada en el Excel: confirmar.', null, false),
    (rid, 'RINES', 1, 'Unidad', 'Cantidad no indicada en el Excel: confirmar.', null, false),
    (rid, 'MANGUERA 3/8', 1, 'Rollo', 'Cantidad no indicada en el Excel: confirmar. FRENOS', null, false);
  insert into public.historial(requisicion_id, de_estado, a_estado, accion, comentario, usuario)
  values (rid, null, 'solicitada', 'Cargada desde el Excel de Compras (Control_Requisiciones_2.xlsx) como REQ-2026-002 · pendiente, sin OC',
          'No venía en el Excel: fecha necesaria; cantidad de los ítems 7, 8, 9, 10, 11, 12, 13, 14, 15, 16 (se dejó 1); precio estimado; impacto operativo y SSTA (se dejó 1 programado; SSTA 2 por los químicos).', uid);

  -- REQ-2026-003 · VEH QHF 496 · Sirey Caballero / Eriberto Ayala
  insert into public.requisiciones(numero, solicitante_id, solicitante_externo, v1_id, empresa, area, centro_costo, tipo, descripcion, justificacion,
                                   proveedor_sugerido, fecha_solicitud, fecha_necesaria, io, ssta, estado, creado_en)
  values (3, uid, 'Sirey Caballero / Eriberto Ayala', 'REQ-2026-003', 'Masser Solutions', 'Mantenimiento', 'QHF496', 'Servicio', 'Reparación de furgón QHF496: latonería y pintura',
          'Observación del Excel: ENVIO CUENTA DE COBRO, RUT Y CERTIFICADO BANCARIO ALL WSAP', 'Adalberto Enrique Suarez Miranda', '2026-10-28', null, 1, 1, 'solicitada', '2026-10-28'::timestamptz + interval '8 hours')
  returning id into rid;
  insert into public.requisicion_items(requisicion_id, descripcion, cantidad, unidad, especificacion, precio_estimado, es_quimico) values
    (rid, 'Reparacion de FUrgon (Latoneria y pintura', 1, 'Unidad', null, 2000000, true);
  insert into public.historial(requisicion_id, de_estado, a_estado, accion, comentario, usuario)
  values (rid, null, 'solicitada', 'Cargada desde el Excel de Compras (Control_Requisiciones_2.xlsx) como REQ-2026-003 · pendiente, sin OC',
          'No venía en el Excel: fecha necesaria; impacto operativo y SSTA (se dejó 1 programado y SSTA 1).', uid);

  -- REQ-2026-004 · PLANCHA # 2 · Sirey Caballero
  insert into public.requisiciones(numero, solicitante_id, solicitante_externo, v1_id, empresa, area, centro_costo, tipo, descripcion, justificacion,
                                   proveedor_sugerido, fecha_solicitud, fecha_necesaria, io, ssta, estado, creado_en)
  values (4, uid, 'Sirey Caballero', 'REQ-2026-004', 'Masser Solutions', 'Mantenimiento', 'PLANCHA # 2', 'Bien', 'Brocas para metal y tornillos avellanados para Plancha #2',
          null, null, '2026-11-09', null, 1, 1, 'solicitada', '2026-11-09'::timestamptz + interval '8 hours')
  returning id into rid;
  insert into public.requisicion_items(requisicion_id, descripcion, cantidad, unidad, especificacion, precio_estimado, es_quimico) values
    (rid, 'Brocas de 1/4 para metal tipo pesado', 4, 'Unidad', null, null, false),
    (rid, 'tornillos cabeza avellanada de 3/8 x 2 1/2 de largo', 30, 'Unidad', null, null, false);
  insert into public.historial(requisicion_id, de_estado, a_estado, accion, comentario, usuario)
  values (rid, null, 'solicitada', 'Cargada desde el Excel de Compras (Control_Requisiciones_2.xlsx) como REQ-2026-004 · pendiente, sin OC',
          'No venía en el Excel: fecha necesaria; precio estimado; impacto operativo y SSTA (se dejó 1 programado y SSTA 1).', uid);

  perform setval('public.requisicion_numero_seq', 4);   -- la próxima será REQ-0005
end $$;
commit;

select r.numero, r.v1_id, r.area, r.centro_costo, r.solicitante_externo, r.prioridad, (select count(*) from public.requisicion_items i where i.requisicion_id = r.id) as items
from public.requisiciones r order by r.numero;
