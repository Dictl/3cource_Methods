BEGIN;
DO $$
DECLARE
    v_product INTEGER;
    v_operation INTEGER;
    v_material INTEGER;
    v_before NUMERIC;
    v_after NUMERIC;
    v_spec NUMERIC;
    v_route NUMERIC;
    v_expected_material NUMERIC;
    v_material_cost NUMERIC;
    v_labor NUMERIC;
    v_material_price NUMERIC;
    v_next_operation INTEGER;
    v_output_unit INTEGER;
    v_hours_10 NUMERIC;
    v_hours_20 NUMERIC;
    v_setup_hours NUMERIC;
BEGIN
    SELECT id INTO v_product FROM product WHERE designation = 'КЛ-01.001';
    SELECT ro.id, m.product_id INTO v_operation, v_material
    FROM route_operation ro JOIN route r ON r.id = ro.route_id
    JOIN route_operation_material m ON m.route_operation_id = ro.id
    WHERE r.product_id = v_product AND m.product_id = (SELECT id FROM product WHERE designation = 'УП-01.001');

    IF NOT EXISTS (SELECT 1 FROM mr_q(v_operation, 1000) WHERE component_id = v_material AND total_quantity = 320) THEN
        RAISE EXCEPTION 'Неверная норма материала операции';
    END IF;
    SELECT total_cost, material_cost INTO v_before, v_material_cost FROM calc_cost(v_product, 1000);
    SELECT SUM(total_cost) INTO v_spec FROM calc_bom(v_product, 1000);
    SELECT SUM(total_cost) INTO v_route FROM sum_mr(v_product, 1000);
    SELECT SUM(total_cost) INTO v_labor FROM calc_labor(v_product, 1000);
    SELECT COALESCE(SUM(ROUND(i.qty * p.price, 2)), 0) INTO v_expected_material
    FROM (
        SELECT t.product_id, t.unit_id, SUM(t.qty) AS qty
        FROM production_route_items(v_product, 1000, NULL) t
        WHERE NOT EXISTS (SELECT 1 FROM route_operation ro WHERE ro.route_id = t.route_id)
          AND NOT EXISTS (SELECT 1 FROM bom_effective(t.product_id))
        GROUP BY t.product_id, t.unit_id
    ) i JOIN product p ON p.id = i.product_id;
    IF v_spec IS NULL OR v_route IS NULL
       OR v_material_cost IS DISTINCT FROM v_expected_material
       OR v_before IS DISTINCT FROM v_expected_material + v_labor THEN
        RAISE EXCEPTION 'Себестоимость должна учитывать разрешённый состав материалов без повторного сложения источников';
    END IF;
    IF NOT EXISTS (SELECT 1 FROM route_operations_report(v_product, 1000)
                   WHERE operation_name = 'Шприцевание и клипсование'
                     AND tooling LIKE '%Насадка шприца%'
                     AND materials LIKE '%Оболочка полиамидная%'
                     AND total_cost > 0) THEN
        RAISE EXCEPTION 'В детализации операции нет оснастки, материалов или стоимости';
    END IF;
    IF NOT EXISTS (SELECT 1 FROM sum_mr(v_product, 1000) WHERE component_id = v_material AND total_quantity = 320) THEN
        RAISE EXCEPTION 'Материал операции отсутствует в своде';
    END IF;
    UPDATE route_operation_material SET quantity = quantity * 2
    WHERE route_operation_id = v_operation AND product_id = v_material;
    SELECT total_cost INTO v_after FROM calc_cost(v_product, 1000);
    SELECT price INTO v_material_price FROM product WHERE id = v_material;
    IF v_after IS DISTINCT FROM v_before + 320 * v_material_price THEN
        RAISE EXCEPTION 'Себестоимость не учитывает изменение нормы материала операции';
    END IF;
    IF NOT EXISTS (SELECT 1 FROM sum_mr((SELECT id FROM product WHERE designation = 'ПК-01.001'), 1000)
                   WHERE component_id = (SELECT id FROM product WHERE designation = 'СР-01.001')) THEN
        RAISE EXCEPTION 'Нормы изготовленного полуфабриката не развёрнуты';
    END IF;

    UPDATE route_operation SET setup_time = 60, result_state = 'Сформованный батон' WHERE id = v_operation;
    SELECT unit_convert(60, time_unit_id, (SELECT id FROM unit WHERE symbol = 'ч'))
    INTO v_setup_hours FROM route_operation WHERE id = v_operation;
    SELECT hours INTO v_hours_10 FROM find_route_deep(v_product, 10, NULL) WHERE operation_id = v_operation;
    SELECT hours INTO v_hours_20 FROM find_route_deep(v_product, 20, NULL) WHERE operation_id = v_operation;
    IF v_hours_20 IS DISTINCT FROM 2 * v_hours_10 - v_setup_hours THEN
        RAISE EXCEPTION 'Подготовительно-заключительное время учитывается не один раз на партию';
    END IF;

    SELECT second.id INTO STRICT v_next_operation
    FROM route_operation first JOIN route_operation second
        ON second.route_id = first.route_id AND second.position_no = first.position_no + 1
    WHERE first.id = v_operation;
    SELECT unit_id INTO STRICT v_output_unit FROM product WHERE id = v_product;
    INSERT INTO route_operation_material (route_operation_id, product_id, quantity, per_quantity, unit_id, source_operation_id)
    VALUES (v_next_operation, v_product, 1, 1, v_output_unit, v_operation);
    IF EXISTS (SELECT 1 FROM sum_mr(v_product, 1000) WHERE component_id = v_product)
       OR NOT EXISTS (SELECT 1 FROM route_operations_report(v_product, 1000)
                      WHERE materials LIKE '%Сформованный батон%') THEN
        RAISE EXCEPTION 'Результат предыдущей операции должен отображаться, но не учитываться как закупка';
    END IF;
    BEGIN
        UPDATE route_operation_material SET source_operation_id = v_next_operation
        WHERE route_operation_id = v_next_operation AND product_id = v_product;
        RAISE EXCEPTION 'Связь операции с собственным результатом ошибочно разрешена';
    EXCEPTION WHEN check_violation THEN
        NULL;
    END;
END $$;
ROLLBACK;
