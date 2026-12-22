BEGIN;

CREATE SCHEMA identidad;
CREATE SCHEMA catalogo;
CREATE SCHEMA pedidos;
CREATE SCHEMA reservas;
CREATE SCHEMA fidelizacion;
CREATE SCHEMA cupones;
CREATE SCHEMA notificaciones;
CREATE SCHEMA sistema;

-- =====================================================================
-- SISTEMA: datos del local, horario, módulos, auditoría, correo,
-- actualizaciones
-- =====================================================================

-- Fila única: la instalación es de un solo local (RNF2).
CREATE TABLE sistema.local (
    id              smallint     PRIMARY KEY DEFAULT 1 CHECK (id = 1),
    nombre          text         NOT NULL,
    razon_social    text,
    direccion       text,
    telefono        text,
    email_contacto  text,
    zona_horaria    text         NOT NULL DEFAULT 'Europe/Madrid',
    tema            jsonb        NOT NULL DEFAULT '{}'::jsonb,  -- colores, logo
    actualizado_en  timestamptz  NOT NULL DEFAULT now()
);

-- Horario de apertura. Varios tramos por día (comida y cena).
-- Horas locales del local (sistema.local.zona_horaria).
CREATE TABLE sistema.horario_semanal (
    id          bigint    GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    dia_semana  smallint  NOT NULL CHECK (dia_semana BETWEEN 1 AND 7),  -- ISO: 1 = lunes
    abre        time      NOT NULL,
    cierra      time      NOT NULL,
    CHECK (cierra > abre)
);

CREATE TABLE sistema.cierre_excepcional (
    fecha   date  PRIMARY KEY,
    motivo  text
);

CREATE TABLE sistema.modulo (
    clave           text         PRIMARY KEY CHECK (clave ~ '^[a-z_]+$'),
    nombre          text         NOT NULL,
    habilitado      boolean      NOT NULL DEFAULT false,
    configuracion   jsonb        NOT NULL DEFAULT '{}'::jsonb,
    actualizado_en  timestamptz  NOT NULL DEFAULT now(),
    actualizado_por bigint       -- FK a identidad.usuario, añadida más abajo
);

-- Tabla puente: un módulo puede depender de varios (la columna única
-- depende_de del ER preliminar solo admitía uno).
CREATE TABLE sistema.modulo_dependencia (
    modulo      text  NOT NULL REFERENCES sistema.modulo (clave) ON DELETE CASCADE,
    depende_de  text  NOT NULL REFERENCES sistema.modulo (clave) ON DELETE RESTRICT,
    PRIMARY KEY (modulo, depende_de),
    CHECK (modulo <> depende_de)
);

-- =====================================================================
-- IDENTIDAD: usuarios, sesiones y tokens de un solo uso
-- =====================================================================

CREATE TABLE identidad.usuario (
    id                 bigint       GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    email              text         NOT NULL,
    hash_contrasena    text         NOT NULL,   -- hash adaptativo (RNF1), nunca la contraseña
    nombre             text         NOT NULL,
    telefono           text,
    rol                text         NOT NULL DEFAULT 'cliente'
                       CHECK (rol IN ('cliente', 'empleado', 'encargado', 'administrador')),
    email_verificado   boolean      NOT NULL DEFAULT false,
    activo             boolean      NOT NULL DEFAULT true,
    intentos_fallidos  smallint     NOT NULL DEFAULT 0,
    bloqueado_hasta    timestamptz,
    creado_en          timestamptz  NOT NULL DEFAULT now(),
    actualizado_en     timestamptz  NOT NULL DEFAULT now(),
    anonimizado_en     timestamptz,             -- borrado a petición (RNF8)
    -- La aplicación normaliza el email; así basta un UNIQUE normal.
    CONSTRAINT usuario_email_minusculas CHECK (email = lower(email)),
    CONSTRAINT usuario_email_unico UNIQUE (email)
);

ALTER TABLE sistema.modulo
    ADD CONSTRAINT modulo_actualizado_por_fk
    FOREIGN KEY (actualizado_por) REFERENCES identidad.usuario (id) ON DELETE SET NULL;

-- Rotación con detección de reutilización: todos los tokens que salen
-- de un mismo inicio de sesión comparten "familia". Si llega un token
-- ya rotado, se revoca la familia entera.
CREATE TABLE identidad.refresh_token (
    id               bigint       GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    usuario_id       bigint       NOT NULL REFERENCES identidad.usuario (id) ON DELETE CASCADE,
    familia          uuid         NOT NULL,
    hash_token       bytea        NOT NULL UNIQUE,  -- SHA-256 del token; el token en claro no se guarda
    creado_en        timestamptz  NOT NULL DEFAULT now(),
    expira_en        timestamptz  NOT NULL,
    usado_en         timestamptz,                   -- cuándo se rotó
    revocado_en      timestamptz,
    agente_usuario   text,
    ip               inet,
    CHECK (expira_en > creado_en)
);
CREATE INDEX refresh_token_usuario_idx ON identidad.refresh_token (usuario_id);
CREATE INDEX refresh_token_familia_idx ON identidad.refresh_token (familia);

-- Verificación de email y restablecimiento de contraseña.
CREATE TABLE identidad.token_un_uso (
    id          bigint       GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    usuario_id  bigint       NOT NULL REFERENCES identidad.usuario (id) ON DELETE CASCADE,
    proposito   text         NOT NULL CHECK (proposito IN ('verificar_email', 'restablecer_contrasena')),
    hash_token  bytea        NOT NULL UNIQUE,
    creado_en   timestamptz  NOT NULL DEFAULT now(),
    expira_en   timestamptz  NOT NULL,
    usado_en    timestamptz,
    CHECK (expira_en > creado_en)
);
CREATE INDEX token_un_uso_usuario_idx ON identidad.token_un_uso (usuario_id, proposito);

-- =====================================================================
-- CATÁLOGO: categorías, productos y alérgenos
-- =====================================================================

CREATE TABLE catalogo.categoria (
    id      bigint    GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    nombre  text      NOT NULL UNIQUE,
    orden   smallint  NOT NULL DEFAULT 0,
    activa  boolean   NOT NULL DEFAULT true
);

CREATE TABLE catalogo.producto (
    id              bigint         GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    categoria_id    bigint         NOT NULL REFERENCES catalogo.categoria (id) ON DELETE RESTRICT,
    nombre          text           NOT NULL,
    descripcion     text,
    precio          numeric(10,2)  NOT NULL CHECK (precio >= 0),  -- IVA incluido
    imagen_url      text,
    orden           smallint       NOT NULL DEFAULT 0,
    disponible      boolean        NOT NULL DEFAULT true,   -- false = agotado hoy
    archivado       boolean        NOT NULL DEFAULT false,  -- true = retirado de la carta
    creado_en       timestamptz    NOT NULL DEFAULT now(),
    actualizado_en  timestamptz    NOT NULL DEFAULT now()
);
CREATE INDEX producto_categoria_idx ON catalogo.producto (categoria_id, orden);
-- Dos productos vivos no pueden llamarse igual; uno archivado sí.
CREATE UNIQUE INDEX producto_nombre_vivo_uq ON catalogo.producto (lower(nombre)) WHERE NOT archivado;

-- Los 14 alérgenos de declaración obligatoria (Reglamento UE 1169/2011).
CREATE TABLE catalogo.alergeno (
    id      smallint  PRIMARY KEY,
    clave   text      NOT NULL UNIQUE,
    nombre  text      NOT NULL
);

CREATE TABLE catalogo.producto_alergeno (
    producto_id  bigint    NOT NULL REFERENCES catalogo.producto (id) ON DELETE CASCADE,
    alergeno_id  smallint  NOT NULL REFERENCES catalogo.alergeno (id) ON DELETE RESTRICT,
    PRIMARY KEY (producto_id, alergeno_id)
);

-- =====================================================================
-- PEDIDOS
-- =====================================================================

-- Número corto del día ("pedido 42") para cocina y recogida.
-- UPDATE ... RETURNING bloquea la fila: sin huecos ni duplicados.
CREATE TABLE pedidos.contador_diario (
    fecha_servicio  date     PRIMARY KEY,
    ultimo_numero   integer  NOT NULL DEFAULT 0
);

CREATE TABLE pedidos.pedido (
    id                   bigint         GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    fecha_servicio       date           NOT NULL,
    numero_dia           integer        NOT NULL CHECK (numero_dia > 0),
    cliente_id           bigint         NOT NULL REFERENCES identidad.usuario (id) ON DELETE RESTRICT,
    estado               text           NOT NULL DEFAULT 'pendiente'
                         CHECK (estado IN ('pendiente', 'aceptado', 'en_preparacion',
                                           'listo', 'entregado', 'cancelado', 'rechazado')),
    -- Importes congelados al crear el pedido; calculados SIEMPRE en el servidor (OE3).
    subtotal             numeric(10,2)  NOT NULL CHECK (subtotal >= 0),
    descuento_cupon      numeric(10,2)  NOT NULL DEFAULT 0 CHECK (descuento_cupon >= 0),
    descuento_puntos     numeric(10,2)  NOT NULL DEFAULT 0 CHECK (descuento_puntos >= 0),
    total                numeric(10,2)  NOT NULL CHECK (total >= 0),
    notas                text,
    recogida_solicitada  timestamptz,   -- NULL = lo antes posible
    recogida_estimada    timestamptz,   -- la fija cocina al aceptar
    motivo_cancelacion   text,
    clave_idempotencia   uuid           NOT NULL,  -- evita pedidos duplicados por doble clic o reintento
    creado_en            timestamptz    NOT NULL DEFAULT now(),
    actualizado_en       timestamptz    NOT NULL DEFAULT now(),
    CONSTRAINT pedido_total_cuadra CHECK (total = subtotal - descuento_cupon - descuento_puntos),
    CONSTRAINT pedido_numero_dia_uq UNIQUE (fecha_servicio, numero_dia),
    CONSTRAINT pedido_idempotencia_uq UNIQUE (cliente_id, clave_idempotencia),
    CONSTRAINT pedido_cancelacion_con_motivo
        CHECK (estado NOT IN ('cancelado', 'rechazado') OR motivo_cancelacion IS NOT NULL)
);
CREATE INDEX pedido_cliente_idx ON pedidos.pedido (cliente_id, creado_en DESC);
-- Tablero Kanban: solo pedidos vivos.
CREATE INDEX pedido_activos_idx ON pedidos.pedido (estado, creado_en)
    WHERE estado IN ('pendiente', 'aceptado', 'en_preparacion', 'listo');

CREATE TABLE pedidos.linea_pedido (
    id               bigint         GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    pedido_id        bigint         NOT NULL REFERENCES pedidos.pedido (id) ON DELETE CASCADE,
    producto_id      bigint         NOT NULL REFERENCES catalogo.producto (id) ON DELETE RESTRICT,
    nombre_producto  text           NOT NULL,                 -- congelado
    precio_unitario  numeric(10,2)  NOT NULL CHECK (precio_unitario >= 0),  -- congelado
    cantidad         smallint       NOT NULL CHECK (cantidad BETWEEN 1 AND 99),
    importe          numeric(10,2)  GENERATED ALWAYS AS (precio_unitario * cantidad) STORED,
    notas            text,                                    -- "sin cebolla"
    CONSTRAINT linea_producto_uq UNIQUE NULLS NOT DISTINCT (pedido_id, producto_id, notas)
);
CREATE INDEX linea_pedido_producto_idx ON pedidos.linea_pedido (producto_id);

-- Historial de estados: da las horas reales de cada paso (seguimiento,
-- tiempos medios de cocina) y quién hizo cada cambio.
CREATE TABLE pedidos.cambio_estado (
    id               bigint       GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    pedido_id        bigint       NOT NULL REFERENCES pedidos.pedido (id) ON DELETE CASCADE,
    estado_anterior  text,
    estado_nuevo     text         NOT NULL,
    usuario_id       bigint       REFERENCES identidad.usuario (id) ON DELETE SET NULL,
    en               timestamptz  NOT NULL DEFAULT now()
);
CREATE INDEX cambio_estado_pedido_idx ON pedidos.cambio_estado (pedido_id, en);

-- =====================================================================
-- RESERVAS (módulo opcional)
-- =====================================================================

CREATE TABLE reservas.reserva (
    id                 bigint       GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    cliente_id         bigint       REFERENCES identidad.usuario (id) ON DELETE SET NULL,  -- NULL: reserva por teléfono
    nombre_contacto    text         NOT NULL,
    telefono_contacto  text,
    fecha_hora         timestamptz  NOT NULL,
    personas           smallint     NOT NULL CHECK (personas BETWEEN 1 AND 50),
    estado             text         NOT NULL DEFAULT 'pendiente'
                       CHECK (estado IN ('pendiente', 'confirmada', 'cancelada',
                                         'no_presentado', 'completada')),
    notas              text,
    creada_por         bigint       REFERENCES identidad.usuario (id) ON DELETE SET NULL,
    creado_en          timestamptz  NOT NULL DEFAULT now(),
    actualizado_en     timestamptz  NOT NULL DEFAULT now()
);
-- Cálculo de aforo por franja: solo cuentan las reservas que ocupan sitio.
CREATE INDEX reserva_franja_idx ON reservas.reserva (fecha_hora)
    WHERE estado IN ('pendiente', 'confirmada');
CREATE INDEX reserva_cliente_idx ON reservas.reserva (cliente_id, fecha_hora DESC);

-- =====================================================================
-- FIDELIZACIÓN (módulo opcional): libro de movimientos + saldo
-- =====================================================================

CREATE TABLE fidelizacion.movimiento_puntos (
    id          bigint       GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    usuario_id  bigint       NOT NULL REFERENCES identidad.usuario (id) ON DELETE RESTRICT,  -- libro inmutable: se anonimiza, no se borra
    pedido_id   bigint       REFERENCES pedidos.pedido (id) ON DELETE RESTRICT,
    tipo        text         NOT NULL
                CHECK (tipo IN ('ganado', 'canjeado', 'devuelto', 'retirado', 'ajuste', 'caducado')),
    puntos      integer      NOT NULL CHECK (puntos <> 0),
    motivo      text,
    creado_por  bigint       REFERENCES identidad.usuario (id) ON DELETE SET NULL,
    creado_en   timestamptz  NOT NULL DEFAULT now(),
    -- Signo coherente con el tipo.
    CHECK (CASE tipo
             WHEN 'ganado'   THEN puntos > 0
             WHEN 'devuelto' THEN puntos > 0   -- se devuelven los canjeados al cancelar
             WHEN 'canjeado' THEN puntos < 0
             WHEN 'retirado' THEN puntos < 0   -- se retiran los ganados al cancelar
             WHEN 'caducado' THEN puntos < 0
             ELSE true
           END),
    CHECK (tipo IN ('ajuste', 'caducado') OR pedido_id IS NOT NULL)
);
-- "Un pedido concede puntos una sola vez" (OE6). Se amplía a cada tipo:
-- un pedido puede ganar Y canjear, pero cada cosa una vez.
CREATE UNIQUE INDEX movimiento_pedido_tipo_uq ON fidelizacion.movimiento_puntos (pedido_id, tipo)
    WHERE pedido_id IS NOT NULL;
CREATE INDEX movimiento_usuario_idx ON fidelizacion.movimiento_puntos (usuario_id, creado_en DESC);

-- Saldo materializado. Lo mantiene el trigger; el CHECK impide el saldo
-- negativo incluso con dos canjes simultáneos (el UPDATE serializa).
CREATE TABLE fidelizacion.saldo_puntos (
    usuario_id      bigint       PRIMARY KEY REFERENCES identidad.usuario (id) ON DELETE CASCADE,
    puntos          integer      NOT NULL DEFAULT 0 CHECK (puntos >= 0),
    actualizado_en  timestamptz  NOT NULL DEFAULT now()
);

CREATE FUNCTION fidelizacion.aplicar_movimiento() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
    -- No vale INSERT ... ON CONFLICT DO UPDATE con NEW.puntos: el CHECK se
    -- evalúa sobre la fila propuesta y un canje (negativo) fallaría siempre.
    INSERT INTO fidelizacion.saldo_puntos (usuario_id) VALUES (NEW.usuario_id)
    ON CONFLICT (usuario_id) DO NOTHING;
    UPDATE fidelizacion.saldo_puntos
       SET puntos = puntos + NEW.puntos, actualizado_en = now()
     WHERE usuario_id = NEW.usuario_id;
    RETURN NEW;
END $$;

CREATE TRIGGER movimiento_actualiza_saldo
    AFTER INSERT ON fidelizacion.movimiento_puntos
    FOR EACH ROW EXECUTE FUNCTION fidelizacion.aplicar_movimiento();

-- El libro es de solo inserción: los errores se corrigen con otro movimiento.
CREATE FUNCTION sistema.prohibir_modificacion() RETURNS trigger
LANGUAGE plpgsql AS $$
BEGIN
    RAISE EXCEPTION 'La tabla %.% es de solo inserción', TG_TABLE_SCHEMA, TG_TABLE_NAME
        USING ERRCODE = 'restrict_violation';
END $$;

CREATE TRIGGER movimiento_solo_insercion
    BEFORE UPDATE OR DELETE ON fidelizacion.movimiento_puntos
    FOR EACH ROW EXECUTE FUNCTION sistema.prohibir_modificacion();

-- =====================================================================
-- CUPONES (módulo opcional)
-- =====================================================================

CREATE TABLE cupones.cupon (
    id                  bigint         GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    codigo              text           NOT NULL UNIQUE CHECK (codigo = upper(codigo) AND codigo ~ '^[A-Z0-9_-]{3,32}$'),
    descripcion         text,
    tipo                text           NOT NULL CHECK (tipo IN ('porcentaje', 'importe_fijo')),
    valor               numeric(10,2)  NOT NULL CHECK (valor > 0),
    pedido_minimo       numeric(10,2)  NOT NULL DEFAULT 0 CHECK (pedido_minimo >= 0),
    valido_desde        timestamptz    NOT NULL DEFAULT now(),
    valido_hasta        timestamptz,
    limite_usos         integer        CHECK (limite_usos > 0),          -- NULL = sin límite
    limite_por_cliente  integer        NOT NULL DEFAULT 1 CHECK (limite_por_cliente > 0),
    activo              boolean        NOT NULL DEFAULT true,
    creado_en           timestamptz    NOT NULL DEFAULT now(),
    CHECK (tipo <> 'porcentaje' OR valor <= 100),
    CHECK (valido_hasta IS NULL OR valido_hasta > valido_desde)
);

-- El cupón apunta al pedido, no al revés: el núcleo no conoce este módulo.
CREATE TABLE cupones.canje_cupon (
    id                  bigint         GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    cupon_id            bigint         NOT NULL REFERENCES cupones.cupon (id) ON DELETE RESTRICT,
    pedido_id           bigint         NOT NULL UNIQUE REFERENCES pedidos.pedido (id) ON DELETE RESTRICT,
    usuario_id          bigint         NOT NULL REFERENCES identidad.usuario (id) ON DELETE RESTRICT,
    descuento_aplicado  numeric(10,2)  NOT NULL CHECK (descuento_aplicado > 0),
    creado_en           timestamptz    NOT NULL DEFAULT now(),
    anulado_en          timestamptz    -- al cancelar el pedido el uso se libera
);
CREATE INDEX canje_cupon_usos_idx ON cupones.canje_cupon (cupon_id, usuario_id) WHERE anulado_en IS NULL;

-- =====================================================================
-- NOTIFICACIONES (módulo opcional): avisos dentro de la web
-- =====================================================================

CREATE TABLE notificaciones.notificacion (
    id          bigint       GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    usuario_id  bigint       NOT NULL REFERENCES identidad.usuario (id) ON DELETE CASCADE,
    tipo        text         NOT NULL,       -- pedido_listo, reserva_confirmada...
    titulo      text         NOT NULL,
    cuerpo      text,
    datos       jsonb        NOT NULL DEFAULT '{}'::jsonb,  -- {"pedido_id": 42}
    leida_en    timestamptz,
    creado_en   timestamptz  NOT NULL DEFAULT now()
);
CREATE INDEX notificacion_no_leidas_idx ON notificaciones.notificacion (usuario_id, creado_en DESC)
    WHERE leida_en IS NULL;

-- =====================================================================
-- SISTEMA (cont.): cola de correo, auditoría, actualizaciones
-- =====================================================================

-- Cola de correo en PostgreSQL (tarea de F3): el envío se reintenta sin
-- bloquear la petición HTTP. Los trabajadores toman filas con
-- SELECT ... FOR UPDATE SKIP LOCKED.
CREATE TABLE sistema.correo_saliente (
    id                bigint       GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    destinatario      text         NOT NULL,
    asunto            text         NOT NULL,
    cuerpo_html       text         NOT NULL,
    cuerpo_texto      text,
    estado            text         NOT NULL DEFAULT 'pendiente'
                      CHECK (estado IN ('pendiente', 'enviado', 'fallido')),
    intentos          smallint     NOT NULL DEFAULT 0,
    siguiente_intento timestamptz  NOT NULL DEFAULT now(),
    ultimo_error      text,
    creado_en         timestamptz  NOT NULL DEFAULT now(),
    enviado_en        timestamptz
);
CREATE INDEX correo_pendiente_idx ON sistema.correo_saliente (siguiente_intento)
    WHERE estado = 'pendiente';

-- Auditoría de acciones administrativas (RF9). Solo inserción.
CREATE TABLE sistema.auditoria (
    id          bigint       GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    usuario_id  bigint       REFERENCES identidad.usuario (id) ON DELETE SET NULL,  -- NULL = sistema o agente
    accion      text         NOT NULL,   -- producto.precio_cambiado, modulo.desactivado...
    entidad     text,
    entidad_id  text,
    datos       jsonb        NOT NULL DEFAULT '{}'::jsonb,   -- {"antes": ..., "despues": ...}
    ip          inet,
    en          timestamptz  NOT NULL DEFAULT now()
);
CREATE INDEX auditoria_en_idx ON sistema.auditoria (en DESC);
CREATE INDEX auditoria_entidad_idx ON sistema.auditoria (entidad, entidad_id);

CREATE TRIGGER auditoria_solo_insercion
    BEFORE UPDATE OR DELETE ON sistema.auditoria
    FOR EACH ROW EXECUTE FUNCTION sistema.prohibir_modificacion();

-- Historial de actualizaciones que ve el administrador (RF8).
-- OJO: una vuelta atrás restaura la copia de la base de datos y borraría
-- lo escrito durante la actualización. El agente guarda su estado en su
-- propio fichero y registra aquí el resultado DESPUÉS de restaurar.
CREATE TABLE sistema.actualizacion (
    id                bigint       GENERATED ALWAYS AS IDENTITY PRIMARY KEY,
    version_origen    text         NOT NULL,
    version_destino   text         NOT NULL,
    estado            text         NOT NULL DEFAULT 'disponible'
                      CHECK (estado IN ('disponible', 'aprobada', 'en_curso', 'completada',
                                        'fallida', 'revertida', 'descartada')),
    notas_version     text,
    aprobada_por      bigint       REFERENCES identidad.usuario (id) ON DELETE SET NULL,
    aprobada_en       timestamptz,
    iniciada_en       timestamptz,
    finalizada_en     timestamptz,
    detalle           text,        -- causa del fallo o de la vuelta atrás
    creado_en         timestamptz  NOT NULL DEFAULT now(),
    CHECK (estado NOT IN ('aprobada', 'en_curso', 'completada', 'fallida', 'revertida')
           OR aprobada_por IS NOT NULL)
);
-- Solo una actualización en marcha a la vez.
CREATE UNIQUE INDEX actualizacion_una_en_curso_uq ON sistema.actualizacion ((true))
    WHERE estado IN ('aprobada', 'en_curso');

-- =====================================================================
-- DATOS DE REFERENCIA (los mismos en todas las instalaciones)
-- =====================================================================

INSERT INTO catalogo.alergeno (id, clave, nombre) VALUES
    ( 1, 'gluten',        'Cereales con gluten'),
    ( 2, 'crustaceos',    'Crustáceos'),
    ( 3, 'huevos',        'Huevos'),
    ( 4, 'pescado',       'Pescado'),
    ( 5, 'cacahuetes',    'Cacahuetes'),
    ( 6, 'soja',          'Soja'),
    ( 7, 'lacteos',       'Leche y derivados'),
    ( 8, 'frutos_cascara','Frutos de cáscara'),
    ( 9, 'apio',          'Apio'),
    (10, 'mostaza',       'Mostaza'),
    (11, 'sesamo',        'Granos de sésamo'),
    (12, 'sulfitos',      'Dióxido de azufre y sulfitos'),
    (13, 'altramuces',    'Altramuces'),
    (14, 'moluscos',      'Moluscos');

INSERT INTO sistema.modulo (clave, nombre, habilitado, configuracion) VALUES
    ('notificaciones', 'Avisos',       true,  '{}'),
    ('reservas',       'Reservas',     false, '{"aforo_por_franja": 40, "duracion_franja_min": 30, "antelacion_max_dias": 30}'),
    ('fidelizacion',   'Fidelización', false, '{"puntos_por_euro": 1, "euros_por_punto": 0.05, "maximo_canje_pct": 50}'),
    ('cupones',        'Cupones',      false, '{}');

-- Dependencias entre módulos: pendientes de cerrar con el prototipo
-- (figura 5 del anteproyecto). Ejemplo:
-- INSERT INTO sistema.modulo_dependencia VALUES ('reservas', 'notificaciones');

COMMIT;
