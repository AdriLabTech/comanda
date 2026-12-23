# Fichero de diseño y documentación de la Base de Datos que vamos a utilizar

En este fichero se explican las decisiones de arquitectura y de diseño de la base de datos de Comanda.

| Fichero | Qué es |
| --- | --- |
| `modelo-er.png` | Diagrama de la estructura: 25 tablas en 8 esquemas, con claves primarias, ajenas y columnas opcionales. |
| `schema.sql` | Script de creación para PostgreSQL 18 (tablas, restricciones, índices, triggers y datos de referencia). |
| `README.md` | Este documento: por qué la base de datos es así. |

![Modelo de datos](modelo-er.png)

El diagrama se ha generado a partir de la base de datos ya creada con `schema.sql`, así que refleja exactamente el script. Las líneas continuas son claves ajenas entre módulos del núcleo; las discontinuas, las que van de un módulo opcional al núcleo.

## 1. Punto de partida

El diseño parte del modelo E-R preliminar del anteproyecto (figura 2) y de sus requisitos (RF1–RF9, RNF1–RNF8, OE2–OE7). Se mantienen sus reglas: dinero en `numeric`, fechas en `timestamptz`, puntos una sola vez por pedido y cada módulo dueño de sus tablas. Donde el modelo preliminar tenía un problema, se ha corregido y se explica en el apartado 9.

Este script es el **diseño de referencia**. En el servidor las tablas las crearán las migraciones de EF Core, que deben reproducir lo mismo. Lo que EF Core no expresa por sí solo (índices parciales, `NULLS NOT DISTINCT`, triggers) se añade en la migración con `migrationBuilder.Sql()`.

## 2. Decisiones generales

| Decisión | Motivo |
| --- | --- |
| **PostgreSQL 18, una base de datos por local** | RNF2: cada instalación es independiente. Así no hace falta una columna `local_id` en cada tabla ni filtrar por local en cada consulta. La tabla `sistema.local` tiene una sola fila (`CHECK (id = 1)`). |
| **Un esquema de PostgreSQL por módulo** (`identidad`, `catalogo`, `pedidos`, `sistema`, `reservas`, `fidelizacion`, `cupones`, `notificaciones`) | El servidor es un monolito modular, y la base de datos sigue la misma división. Se ve qué tablas son de cada módulo y se pueden dar permisos por esquema. |
| **Dependencias solo de módulo opcional a núcleo** | Un módulo opcional (reservas, fidelización, cupones, avisos) puede apuntar al núcleo, pero el núcleo nunca apunta a un módulo opcional. Así, desactivar o recortar un módulo (el anteproyecto prevé recortar cupones, fidelización y reservas si hay retraso) no obliga a tocar las tablas del núcleo. |
| **Claves `bigint GENERATED ALWAYS AS IDENTITY`** | Son más pequeñas y rápidas que un UUID, y EF Core las maneja sin configuración. Que un id sea predecible no es un problema de seguridad: el acceso se controla con autorización (OE2: 403 al acceder a lo de otro usuario), no ocultando ids. |
| **Dinero en `numeric(10,2)`** | Es exacto. `float` produce errores de redondeo (0,1 + 0,2 ≠ 0,3) inaceptables en importes. |
| **Fechas en `timestamptz`** | Se guardan en UTC y se convierten con la zona horaria del local (`sistema.local.zona_horaria`, `Europe/Madrid`). Evita errores en los cambios de hora. |
| **Estados en `text` + `CHECK`** en vez de `ENUM` | Añadir o quitar un valor de un `ENUM` de PostgreSQL complica las migraciones; cambiar un `CHECK` es una migración normal. La base de datos sigue rechazando estados inventados. |
| **Restricciones en la base de datos, no solo en el código** | Lo que no puede romperse nunca (totales que cuadran, saldo no negativo, un canje por pedido…) se protege también aquí. Si un fallo del servidor o un script manual lo intenta, la base de datos lo rechaza. La lógica que cambia, como las transiciones del pedido, se queda en el código. |
| **No se borra lo que tiene historia** | Productos con pedidos se archivan (`archivado`), usuarios se anonimizan (`anonimizado_en`). Las claves ajenas con `ON DELETE RESTRICT` lo garantizan. |

## 3. Identidad

- **`usuario`**: una sola tabla para clientes y personal, con `rol` (`cliente`, `empleado`, `encargado`, `administrador`). Los cuatro roles son fijos y los permisos de cada uno viven en el código; una tabla de permisos configurables sería complejidad que nadie ha pedido (RF1).
- **Email** se guarda en minúsculas (`CHECK (email = lower(email))`) y es único. Así `Ana@x.com` y `ana@x.com` no pueden ser dos cuentas, sin necesitar la extensión `citext`.
- **`hash_contrasena`**: solo el hash adaptativo, nunca la contraseña (RNF1). **`intentos_fallidos`** y **`bloqueado_hasta`** permiten bloquear temporalmente la cuenta ante ataques de fuerza bruta.
- **Borrado a petición** (RNF8): la cuenta no se borra, porque sus pedidos deben seguir cuadrando; se sustituyen sus datos personales y se marca `anonimizado_en`.
- **`refresh_token`**: se guarda el **hash** del token (si alguien lee la base de datos no obtiene sesiones válidas). Cada token rotado marca `usado_en`; todos los tokens de un mismo inicio de sesión comparten `familia`. Si llega un token ya usado, alguien lo ha robado y se revoca la familia entera (rotación con detección de reutilización, RNF1).
- **`token_un_uso`**: verificación de email y restablecimiento de contraseña, también hasheados, con caducidad y de un solo uso.

Si el ADR de la fase 1 elige ASP.NET Core Identity, sus tablas sustituyen a este esquema y el resto de claves ajenas apuntan a su tabla de usuarios.

## 4. Catálogo

- **`categoria` → `producto`** como en el modelo preliminar.
- **`disponible` y `archivado` son cosas distintas**: `disponible = false` es "agotado hoy" (sigue en la carta, no se puede pedir); `archivado = true` es "retirado de la carta" (se conserva para el historial de pedidos). El nombre solo es único entre productos no archivados (índice único parcial).
- **Alérgenos** (`alergeno`, `producto_alergeno`): no estaban en el anteproyecto, pero el Reglamento (UE) 1169/2011 obliga a informar de los 14 alérgenos en la carta. Son dos tablas pequeñas, y la lista viene cargada en el script.
- Los precios llevan el IVA incluido, como se muestran en la carta. El desglose fiscal queda fuera: Comanda no es un TPV ni emite facturas.

## 5. Pedidos

- **El carrito no se guarda en la base de datos.** Vive en el cliente y el servidor recalcula precios al crear el pedido (OE3). Guardarlo añadiría dos tablas y problemas de sincronización (productos que se agotan mientras están en un carrito) a cambio de poco. Si se quiere continuar el carrito en otro dispositivo, se añade después sin tocar el resto.
- **Importes congelados**: `linea_pedido` copia `nombre_producto` y `precio_unitario`. Si mañana sube el precio, los pedidos antiguos no cambian. `importe` es una columna generada (`precio_unitario * cantidad`).
- **`CHECK total = subtotal − descuento_cupon − descuento_puntos`**: el pedido guarda cuánto se descontó por cada vía, sin claves ajenas a los módulos opcionales, y la base de datos impide que el total no cuadre.
- **`numero_dia`** ("pedido 42"): número corto para cocina y para que el cliente lo diga al recoger. Sale de `contador_diario` con `UPDATE … RETURNING`, que bloquea la fila y evita números repetidos aunque entren dos pedidos a la vez. `UNIQUE (fecha_servicio, numero_dia)` lo asegura.
- **`clave_idempotencia`**: la web genera un UUID por intento de pedido. Si el móvil reenvía la petición (doble clic o red inestable), el `UNIQUE (cliente_id, clave_idempotencia)` evita un pedido duplicado y el servidor devuelve el ya creado.
- **Estados**: `pendiente → aceptado → en_preparacion → listo → entregado`, más `cancelado` y `rechazado` (que exigen motivo). Qué transiciones son válidas lo decide el código (error `INVALID_ORDER_TRANSITION`, OE3); la base de datos solo impide valores inventados.
- **`cambio_estado`**: historial de cada cambio con hora y empleado. Da el seguimiento del cliente, los tiempos reales de cocina para las cifras del día y quién hizo qué.
- **Índice parcial de pedidos activos**: el tablero Kanban solo consulta pedidos vivos, y el índice solo contiene esos, así que no crece con el historial.

## 6. Módulos opcionales

**Reservas.** `cliente_id` es opcional: el personal también apunta reservas por teléfono, con nombre y teléfono de contacto. El aforo por franja, la duración de la franja y la antelación máxima van en la configuración del módulo. Para que dos reservas simultáneas no superen el aforo, el servidor debe comprobarlo dentro de una transacción con `pg_advisory_xact_lock` sobre la franja; un `CHECK` no puede sumar filas de otras reservas.

**Fidelización.** Libro de movimientos (`movimiento_puntos`) más saldo materializado (`saldo_puntos`):

- Cada cambio de puntos es una fila con su tipo (`ganado`, `canjeado`, `devuelto`, `retirado`, `ajuste`, `caducado`) y su signo comprobado. El libro es de **solo inserción** (un trigger impide `UPDATE` y `DELETE`): un error se corrige con otro movimiento, como en contabilidad, y siempre se puede explicar un saldo.
- El trigger `movimiento_actualiza_saldo` actualiza `saldo_puntos`, y su `CHECK (puntos >= 0)` hace que un canje sin saldo falle. Como el `UPDATE` bloquea la fila del saldo, dos canjes simultáneos no pueden dejarlo en negativo.
- **`UNIQUE (pedido_id, tipo)`** en vez del `pedido_id` único del modelo preliminar: un mismo pedido puede canjear puntos y también ganarlos, pero cada cosa una sola vez (OE6).
- Si se cancela un pedido, se registran `devuelto` (los canjeados vuelven) y `retirado` (los ganados se quitan).

**Cupones.** `cupon` guarda tipo (`porcentaje` ≤ 100 o `importe_fijo`), validez, pedido mínimo y límites de uso. `canje_cupon` apunta al pedido con `pedido_id` único (un cupón por pedido). El código va en mayúsculas para que no haya dos cupones que solo se diferencien en eso. Al cancelar un pedido se marca `anulado_en` y el uso deja de contar para el límite. Para respetar `limite_usos` con canjes simultáneos, el servidor bloquea el cupón (`SELECT … FOR UPDATE`) antes de contar sus usos.

**Notificaciones.** Avisos dentro de la web (pedido listo, reserva confirmada), con `leida_en`. El índice parcial solo guarda las no leídas, que es lo que consulta la campana de avisos.

## 7. Sistema

- **`modulo`**: estado y configuración de cada módulo activable (RF7). La configuración es `jsonb` porque cada módulo tiene parámetros distintos; el servidor valida su forma. Una tabla tipada por módulo serían cuatro tablas de una fila.
- **`modulo_dependencia`**: tabla puente en vez de la columna `depende_de` del modelo preliminar, que solo permitía una dependencia por módulo. Las dependencias concretas quedan pendientes de cerrar con el prototipo (figura 5); el script incluye un ejemplo comentado. Que no haya ciclos lo comprueba el servidor.
- **`horario_semanal`** y **`cierre_excepcional`**: varios tramos por día (comida y cena) y días cerrados. Sirven para la hora de recogida y para las franjas de reserva.
- **`correo_saliente`**: cola de correo en PostgreSQL (tarea de la fase 3). La petición HTTP no espera al servidor SMTP; un proceso en segundo plano envía con reintentos usando `FOR UPDATE SKIP LOCKED`. No hace falta una cola externa (el anteproyecto las descarta).
- **`auditoria`** (RF9): quién hizo qué acción, sobre qué entidad, con los datos de antes y después en `jsonb`. De solo inserción, como el libro de puntos.
- **`actualizacion`** (RF8): historial de versiones que ve el administrador. Un índice único parcial impide dos actualizaciones en marcha a la vez, y una actualización aprobada siempre tiene aprobador.
  **Ojo:** una vuelta atrás restaura la copia de seguridad de la base de datos y borra lo escrito durante la actualización. Por eso el agente guarda su propio estado en un fichero y registra el resultado aquí **después** de restaurar.

## 8. Qué queda fuera y por qué

- **Versión del esquema**: la lleva la tabla `__EFMigrationsHistory` que crea EF Core; una tabla propia la duplicaría.
- **Mesas y sala, reparto, inventario, pagos online, varios locales**: fuera del alcance del anteproyecto (2.3.3).
- **Búsqueda de la carta**: con unas decenas de productos basta `ILIKE`. Si creciera, se añade `pg_trgm`.
- **Usuarios de la base de datos**: se recomienda un usuario propietario para las migraciones y otro con permisos mínimos para la aplicación (sin `UPDATE`/`DELETE` sobre `auditoria`). Las contraseñas van en variables de entorno (RNF6), no en este script.

## 9. Cambios respecto al modelo E-R preliminar

| Modelo preliminar | Ahora | Motivo |
| --- | --- | --- |
| `Pedido.cupon_id` | `cupones.canje_cupon.pedido_id` | El núcleo no debe depender de un módulo opcional. |
| `MovimientoPuntos.pedido_id` único | Único por `(pedido_id, tipo)` | Un pedido puede canjear y ganar puntos a la vez. |
| `Modulo.depende_de` (una columna) | Tabla `modulo_dependencia` | Un módulo puede depender de varios. |
| Sin saldo de puntos | `saldo_puntos` mantenido por trigger | Saldo no negativo garantizado por la base de datos. |
| — | `refresh_token`, `token_un_uso`, `correo_saliente` | Necesarios para F3 (sesiones con rotación, verificación por correo). |
| — | `cambio_estado`, `numero_dia`, `clave_idempotencia` | Seguimiento, recogida y pedidos duplicados. |
| — | `alergeno`, `producto_alergeno` | Obligación legal de informar de alérgenos. |
| — | `local`, `horario_semanal`, `cierre_excepcional`, `actualizacion`, `notificacion` | Ajustes del local, horario, panel de actualizaciones y avisos que pide el alcance. |

## 10. Cómo probarlo

```bash
podman run -d --rm --name comanda-db -e POSTGRES_PASSWORD=dev -e POSTGRES_DB=comanda postgres:18
podman exec -i comanda-db psql -U postgres -d comanda -v ON_ERROR_STOP=1 < schema.sql
```

El script se ha probado en PostgreSQL 18.7: crea las 25 tablas, y 30 casos de prueba comprobaron que las restricciones rechazan lo que deben (email duplicado, total que no cuadra, puntos dos veces por el mismo pedido, saldo negativo, borrar auditoría, dos actualizaciones a la vez, etc.) y aceptan los datos válidos.
