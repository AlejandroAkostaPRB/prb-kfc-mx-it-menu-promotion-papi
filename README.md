# prb-kfc-mx-it-menu-promotion-papi

PAPI interna Mule 4 para el paso a producción programado del RSP. Este corte cubre la programación y el paso 11 hasta la confirmación del merge. El proyecto usa el parent POM 1.0.0, Java 17 y el runtime Mule 4.9 LTS del parent. El scheduler es el único punto de entrada de producción.

## Ejecución del paso 11

1. El scheduler reclama en PostgreSQL una salida vencida o un seguimiento pendiente. `FOR UPDATE SKIP LOCKED` y el token creciente de reclamo separan a las réplicas. La base rechaza las observaciones de una concesión anterior.
2. Al iniciar, PostgreSQL vuelve a comprobar el calendario del ambiente, la cancelación, la generación vigente de V031, la revisión de contenido, la integridad, la compuerta y la certificación de esa generación. Las condiciones de auditoría y emergencia se toman del contrato de elegibilidad. El inicio del paso 11 fija la frontera de cancelación y guarda la intención de envío, la correlación, la certificación y el identificador que espera YRG.
3. La PAPI usa la credencial de promoción para llamar a `POST /api/v1/instances/merges`. Según el contrato activo de YRG, `mergeId` es el identificador numérico de generación de YRG. El ID compuesto de staging y el ID numérico de YRG se conservan por separado.
4. Un rechazo duplicado, un timeout o una caída tras guardar la intención llevan a conciliación con `GET /api/v1/instances/merges/{mergeId}` en vueltas posteriores. Los `404` se siguen consultando hasta el plazo configurado. Después, la salida pasa a `ON_HOLD`. Un operador autorizado puede usar `resume_reconciliation` con una referencia de revisión para reactivar exclusivamente el GET. El release mantiene su identidad original y su historial.
5. Para confirmar el paso 11, el GET debe devolver `TERMINADO` con el mismo origen, generación e identificador, y con el destino productivo configurado. Se guarda la evidencia y el estado queda en `MERGE_CONFIRMED`. El RSP queda pendiente de los pasos siguientes.

## Conexión y permisos

- Usar `dbmenu_staging_v2` por JDBC con TLS `verify-full` y un usuario exclusivo por ambiente. El runtime requiere `USAGE` sobre `menu_promotion` y permiso de ejecución para `claim(text,integer)`, `begin_merge(uuid,bigint,integer)` y `record_merge(uuid,bigint,bigint,text,jsonb,integer)`. Las tablas quedan bajo el dueño de la migración. El productor de staging tiene acceso a `schedule`, `cancel` y al mapeo autoritativo de elegibilidad. La recuperación supervisada usa un rol de operador con permiso de ejecución sobre `resume_reconciliation`.
- Suministrar al empaquetar o desplegar `properties/secure/secure-<env>.properties` y la propiedad `secure.key`. Las claves del archivo son `stg.db.host`, `stg.db.port`, `stg.db.database`, `stg.db.user`, `stg.db.password`, `yrg.clientId` y `yrg.clientSecret`. La PAPI usa HTTPS hacia `yrg.host`, `yrg.port` y `yrg.basePath`. `env` admite `dev`, `uat` y `prod`. Los valores reales se aprovisionan fuera del repositorio.
- El scheduler se entrega con `promotion.schedulerInitialState=stopped` y `promotion.executionEnabled=false`. En una activación autorizada se requiere `started` y `true`, además de la conectividad, permisos, funciones de staging y credencial acordados. Configurar una concesión mayor que el tiempo máximo de una vuelta de JDBC y HTTP. Los valores iniciales de concesión, consulta y plazo son 90 s, 30 s y 1800 s.
- El día de ejecución se calcula como T-1 en la zona horaria de la fila de calendario. La hora se configura por ambiente. Los días iniciales son lunes a jueves y las fechas recurrentes bloqueadas son 24-dic, 31-dic y 10-may. Una salida fuera del calendario queda en espera para reprogramación; la función no la mueve automáticamente.

## Integración pendiente con staging

El vault cita `business.fn_request_promotion`, `business.fn_finish_promotion` y `business.rsp_promotions`. El workspace contiene el contrato de generación V031, pero no el DDL ni las firmas verificables del dominio de certificación y promoción. Por eso [la migración propuesta](db/proposed/promotion.sql) define un contrato aislado en `menu_promotion`, con una unión verificable a V031 y `business.rsp_releases`. La migración se ensayó contra tablas de prueba.

Antes de llevarla al staging de PRB, su equipo debe mapear el último veredicto autoritativo del robot sobre la generación vigente, la auditoría y el conflicto con emergencias a `eligibility`. El mapeo debe actualizarse de forma transaccional con la certificación y su revocación o reemplazo. Ese productor debe llamar a `schedule` para registrar el RSP, release, generación, origen, certificación y correlación; la cancelación pasa por `cancel`. Integrar ese contrato con las tablas y funciones existentes requiere confirmar las firmas reales, reconciliar el estado de `rsp_promotions` y acordar la migración definitiva.

## Contratos de los pasos posteriores

| Paso | Entrada y evidencia de éxito | Dependencia para conectarlo |
| --- | --- | --- |
| 12 · Copia | RSP, generación certificada y referencia del paquete probado. Resultado verificable de la copia al directorio productivo. | Script de copia de PRB y su forma de invocación. |
| 12.1 · Submit | Paquete copiado, lista de distribución y programación completa. Identificador o confirmación del submit. | Contrato de ACM y evidencia que confirma el resultado. Depende del paso 12. |
| 13.1a · Toma de pedidos | Merge confirmado y configuración de toma de pedidos de la generación. Resultado de la aplicación en el destino productivo. | Confirmar que el contrato productivo de `POST /order-taking` cumple V03 y A23. |
| 13.1b · Señal al contact center | Merge confirmado, fecha de aplicación y servidor productivo. Confirmación de que la señal quedó registrada. | Tabla, procedimiento y servidor acordados con PRB. La rama de contact center avanza a partir del merge y puede avanzar en paralelo con la de copia y submit. |
| 13.2 · Relectura | Instancia productiva y correlación. Identificador del refresco y evidencia de ejecución. | Confirmar la firma de `fn_finish_promotion`, la coordinación con `menu.fn_enqueue_refresh` y el momento de publicación. |
| 14 · Cierre | Evidencia de todos los pasos aplicables. Estado final del RSP y evidencia del aviso. | Contrato de cierre en staging y medio de notificación de PRB. |

## Verificación local

Desde la raíz del proyecto, con Java 17 y las dependencias Maven disponibles:

```powershell
$env:JAVA_HOME = 'C:/Program Files/Java/jdk-17'
mvn -B -o package
./scripts/test-staging-postgres.ps1 -PostgresBin 'C:/ruta/al/bin-de-postgresql' -Java17 $env:JAVA_HOME
```

La prueba de base arranca PostgreSQL en loopback con un clúster y credencial temporales. Usa dos conexiones para verificar el reclamo excluyente mientras la primera transacción sigue abierta. También verifica calendario, cancelación, revocación, recuperación, duplicado, plazo y persistencia del paso 11.
