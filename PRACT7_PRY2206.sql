/* ===========================================================
   [CASO CLÍNICA MAXSALUD] – Procesamiento Pagos Morosos
   Fecha: 2026-02-21
   =========================================================== */

-- ==========================================================
-- 1. VARIABLES BIND
-- Declaración de variables que se usarán en todo el script
-- b_anno: año de referencia para procesar el anterior
-- b_total_proc: almacena total de registros procesados
-- ==========================================================
VAR b_anno NUMBER;
VAR b_total_proc NUMBER;

-- ==========================================================
-- 2. ASIGNACIÓN DE VALOR
-- Se asigna el año 2026 para procesar morosos del 2025
-- Modificar este valor según el año que se necesite procesar
-- Los datos disponibles están en años 2023, 2024, 2025 y 2026
-- ==========================================================
EXEC :b_anno := 2026;

-- ==========================================================
-- 3. LIMPIEZA DE TABLA Y TIPOS
-- Se trunca la tabla destino para nueva carga de datos
-- Se eliminan tipos de objetos si existen para recrearlos
-- Esto evita errores de dependencias al compilar
-- ==========================================================
BEGIN
   EXECUTE IMMEDIATE 'TRUNCATE TABLE PAGO_MOROSO';
EXCEPTION
   WHEN OTHERS THEN NULL;
END;
/

BEGIN
   EXECUTE IMMEDIATE 'DROP TYPE arr_multas FORCE';
EXCEPTION
   WHEN OTHERS THEN NULL;
END;
/

BEGIN
   EXECUTE IMMEDIATE 'DROP TYPE tipo_multa FORCE';
EXCEPTION
   WHEN OTHERS THEN NULL;
END;
/

-- ==========================================================
-- 4. PACKAGE PKG_MOROSIDAD
-- Contiene variables públicas para valores de multa y descuento
-- Incluye función que calcula descuento para pacientes > 70 años
-- La función consulta tabla PORC_DESCTO_3RA_EDAD para obtener %
-- ==========================================================
CREATE OR REPLACE PACKAGE PKG_MOROSIDAD IS
    v_valor_multa NUMBER(6) := 0;
    v_valor_desc_multa NUMBER(6) := 0;
    
    FUNCTION F_OBT_DESC_MULTA(p_edad NUMBER, p_valor_multa NUMBER) RETURN NUMBER;
END PKG_MOROSIDAD;
/

CREATE OR REPLACE PACKAGE BODY PKG_MOROSIDAD IS
    FUNCTION F_OBT_DESC_MULTA(p_edad NUMBER, p_valor_multa NUMBER) RETURN NUMBER IS
        v_porcentaje_desc NUMBER(4);
        v_monto_descuento NUMBER(6) := 0;
    BEGIN
        IF p_edad > 70 THEN
            BEGIN
                SELECT porcentaje_descto INTO v_porcentaje_desc
                FROM PORC_DESCTO_3RA_EDAD
                WHERE p_edad BETWEEN anno_ini AND anno_ter;
                v_monto_descuento := ROUND(p_valor_multa * (v_porcentaje_desc / 100));
                v_valor_desc_multa := v_monto_descuento;
            EXCEPTION
                WHEN NO_DATA_FOUND THEN
                    v_monto_descuento := 0;
                    v_valor_desc_multa := 0;
            END;
        ELSE
            v_monto_descuento := 0;
            v_valor_desc_multa := 0;
        END IF;
        RETURN v_monto_descuento;
    END F_OBT_DESC_MULTA;
END PKG_MOROSIDAD;
/

-- ==========================================================
-- 5. FUNCIÓN ALMACENADA
-- Obtiene el nombre de la especialidad médica según su ID
-- Recibe como parámetro el código de especialidad (esp_id)
-- Retorna el nombre o 'NO ESPECIFICADA' si no encuentra
-- ==========================================================
CREATE OR REPLACE FUNCTION FN_OBT_NOMBRE_ESPECIALIDAD(p_esp_id NUMBER) RETURN VARCHAR2 IS
    v_nombre VARCHAR2(25);
BEGIN
    SELECT nombre INTO v_nombre FROM ESPECIALIDAD WHERE esp_id = p_esp_id;
    RETURN v_nombre;
EXCEPTION
    WHEN NO_DATA_FOUND THEN RETURN 'NO ESPECIFICADA';
END FN_OBT_NOMBRE_ESPECIALIDAD;
/

-- ==========================================================
-- 6. TIPOS VARRAY PARA MULTAS
-- tipo_multa: objeto que almacena nombre especialidad y valor día
-- arr_multas: colección de hasta 9 especialidades con sus multas
-- Se usa para evitar consultas SQL dentro del cursor principal
-- ==========================================================
CREATE OR REPLACE TYPE tipo_multa IS OBJECT(especialidad VARCHAR2(25), valor_dia NUMBER(6));
/

CREATE OR REPLACE TYPE arr_multas IS VARRAY(9) OF tipo_multa;
/

-- ==========================================================
-- 7. PROCEDIMIENTO AUXILIAR DE INSERCIÓN
-- Inserta un registro en tabla PAGO_MOROSO de forma modular
-- Recibe el registro completo y contador por referencia
-- Maneja excepción de duplicados para evitar errores
-- ==========================================================
CREATE OR REPLACE PROCEDURE SP_INSERTA_PAGO_MOROSO(p_registro IN PAGO_MOROSO%ROWTYPE, p_total IN OUT NUMBER) IS
BEGIN
    INSERT INTO PAGO_MOROSO VALUES p_registro;
    p_total := p_total + 1;
EXCEPTION
    WHEN DUP_VAL_ON_INDEX THEN NULL;
END SP_INSERTA_PAGO_MOROSO;
/

-- ==========================================================
-- 8. PROCEDIMIENTO PRINCIPAL
-- Procesa todas las atenciones con pago moroso del año indicado
-- Calcula multas según especialidad usando VARRAY
-- Aplica descuentos para pacientes mayores de 70 años
-- Genera observaciones con edad y aplicación de descuento
-- ==========================================================
CREATE OR REPLACE PROCEDURE SP_GENERA_PAGO_MOROSO(
    p_anno_proceso IN NUMBER,
    p_total_procesados OUT NUMBER,
    p_total_insertados OUT NUMBER,
    p_total_con_multa OUT NUMBER
) IS
    v_multas arr_multas;
    v_anno_procesar NUMBER(4);
    v_edad NUMBER(3);
    v_dias_mora NUMBER(3);
    v_valor_dia NUMBER(6);
    v_monto_multa NUMBER(6);
    v_descuento NUMBER(6);
    v_multa_final NUMBER(6);
    v_obs VARCHAR2(100);
    v_nom_esp VARCHAR2(25);
    v_encontro BOOLEAN;
    
    -- Cursor que obtiene atenciones con fecha_pago > fecha_venc_pago
    -- del año anterior al parámetro recibido
    -- Incluye cálculo de días de diferencia directamente en SELECT
    CURSOR cur_morosos(p_anno NUMBER) IS
        SELECT a.ate_id, a.costo, a.pac_run,
               p.pnombre || ' ' || p.snombre || ' ' || p.apaterno || ' ' || p.amaterno AS nombre,
               p.dv_run, p.fecha_nacimiento, pa.fecha_venc_pago, pa.fecha_pago, m.esp_id,
               (pa.fecha_pago - pa.fecha_venc_pago) AS dias_diferencia
        FROM ATENCION a
        JOIN PAGO_ATENCION pa ON a.ate_id = pa.ate_id
        JOIN PACIENTE p ON a.pac_run = p.pac_run
        JOIN MEDICO m ON a.med_run = m.med_run
        WHERE EXTRACT(YEAR FROM pa.fecha_pago) = p_anno
          AND pa.fecha_pago > pa.fecha_venc_pago
        ORDER BY pa.fecha_venc_pago, p.apaterno;
    
    v_reg cur_morosos%ROWTYPE;
    v_ins PAGO_MOROSO%ROWTYPE;
BEGIN
    -- El año a procesar es siempre el anterior al parámetro
    v_anno_procesar := p_anno_proceso - 1;
    
    -- Carga de multas en VARRAY según tabla de negocio
    v_multas := arr_multas(
        tipo_multa('Medicina General', 1200),
        tipo_multa('Traumatologia', 1300),
        tipo_multa('Neurologia', 1700),
        tipo_multa('Pediatria', 1700),
        tipo_multa('Oftalmologia', 1900),
        tipo_multa('Geriatria', 1100),
        tipo_multa('Ginecologia', 2000),
        tipo_multa('Gastroenterologia', 2000),
        tipo_multa('Dermatologia', 2300)
    );
    
    -- Inicialización de contadores de salida
    p_total_procesados := 0;
    p_total_insertados := 0;
    p_total_con_multa := 0;
    
    OPEN cur_morosos(v_anno_procesar);
    
    LOOP
        FETCH cur_morosos INTO v_reg;
        EXIT WHEN cur_morosos%NOTFOUND;
        
        p_total_procesados := p_total_procesados + 1;
        v_dias_mora := v_reg.dias_diferencia;
        
        -- Cálculo de edad del paciente en años
        v_edad := TRUNC(MONTHS_BETWEEN(SYSDATE, v_reg.fecha_nacimiento) / 12);
        
        -- Obtención de nombre de especialidad médica
        v_nom_esp := FN_OBT_NOMBRE_ESPECIALIDAD(v_reg.esp_id);
        
        -- Búsqueda de valor de multa en VARRAY por especialidad
        v_valor_dia := 0;
        v_encontro := FALSE;
        
        FOR i IN 1..v_multas.COUNT LOOP
            IF v_nom_esp = v_multas(i).especialidad THEN
                v_valor_dia := v_multas(i).valor_dia;
                v_encontro := TRUE;
                EXIT;
            END IF;
        END LOOP;
        
        -- Cálculo de monto de multa total
        IF v_encontro AND v_dias_mora > 0 THEN
            v_monto_multa := v_valor_dia * v_dias_mora;
            p_total_con_multa := p_total_con_multa + 1;
        ELSE
            v_monto_multa := 0;
        END IF;
        
        -- Aplicación de descuento por edad usando función del package
        PKG_MOROSIDAD.v_valor_multa := v_monto_multa;
        v_descuento := PKG_MOROSIDAD.F_OBT_DESC_MULTA(v_edad, v_monto_multa);
        v_multa_final := v_monto_multa - v_descuento;
        
        -- Generación de observación según formato requerido
        IF v_edad > 70 THEN
            v_obs := 'Paciente tenia ' || v_edad || ' a la fecha de atencion. Se aplico descuento paciente mayor a 70 anios';
        ELSE
            v_obs := NULL;
        END IF;
        
        -- Asignación de valores al registro de inserción
        v_ins.pac_run := v_reg.pac_run;
        v_ins.pac_dv_run := v_reg.dv_run;
        v_ins.pac_nombre := v_reg.nombre;
        v_ins.ate_id := v_reg.ate_id;
        v_ins.fecha_venc_pago := v_reg.fecha_venc_pago;
        v_ins.fecha_pago := v_reg.fecha_pago;
        v_ins.dias_morosidad := v_dias_mora;
        v_ins.especialidad_atencion := v_nom_esp;
        v_ins.costo_atencion := v_reg.costo;
        v_ins.monto_multa := v_multa_final;
        v_ins.observacion := v_obs;
        
        -- Llamada al procedimiento auxiliar para insertar
        SP_INSERTA_PAGO_MOROSO(v_ins, p_total_insertados);
        
    END LOOP;
    
    CLOSE cur_morosos;
    
    -- Confirmación de transacción si hay registros procesados
    IF p_total_procesados > 0 THEN
        COMMIT;
    END IF;
END SP_GENERA_PAGO_MOROSO;
/

-- ==========================================================
-- 9. BLOQUE EJECUTOR
-- Llama al procedimiento principal pasando el año de la variable bind
-- Captura los totales en variables locales y los muestra por pantalla
-- Asigna el total procesado a la variable bind de salida
-- ==========================================================
SET SERVEROUTPUT ON;

DECLARE
    v_proc NUMBER := 0;
    v_ins NUMBER := 0;
    v_mult NUMBER := 0;
BEGIN
    SP_GENERA_PAGO_MOROSO(:b_anno, v_proc, v_ins, v_mult);
    :b_total_proc := v_proc;
    
    DBMS_OUTPUT.PUT_LINE('Procesados: ' || v_proc);
    DBMS_OUTPUT.PUT_LINE('Insertados: ' || v_ins);
    DBMS_OUTPUT.PUT_LINE('Con multa: ' || v_mult);
END;
/

-- ==========================================================
-- 10. VALIDACIÓN FINAL
-- Consultas de verificación de datos generados
-- Muestra total de registros y contenido de la tabla
-- Ordenados por fecha de vencimiento y nombre de paciente
-- ==========================================================
SELECT COUNT(*) AS total_registros FROM PAGO_MOROSO;

SELECT pac_run, pac_dv_run, pac_nombre, ate_id,
       TO_CHAR(fecha_venc_pago, 'DD/MM/YYYY') AS fecha_venc,
       TO_CHAR(fecha_pago, 'DD/MM/YYYY') AS fecha_pago,
       dias_morosidad, especialidad_atencion,
       costo_atencion, monto_multa, observacion
FROM PAGO_MOROSO
ORDER BY fecha_venc_pago, pac_nombre;