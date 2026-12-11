BEGIN;
DO $$
DECLARE
    v_variant INTEGER;
    v_variant2 INTEGER;
    v_report JSONB;
    v_issue JSONB;
    v_context JSONB;
    v_weight NUMERIC;
    v_qty NUMERIC;
    v_temp_product INTEGER;
    v_slots TEXT[];
    v_fun INTEGER;
    v_fn INTEGER;
BEGIN
    -- 1. Корректная конфигурация: полиамидная оболочка Ø60 + фарш + клипсы Ø60, специи не выбраны
    v_variant := create_variant(210, '{"brew_temp": 90}'::JSONB,
                                '{"casing": 12, "farsh": 14, "clip": 13}'::JSONB);
    IF v_variant IS NULL THEN RAISE EXCEPTION 'Вариант не создан'; END IF;

    -- повторный вызов с тем же составом возвращает тот же вариант
    v_variant2 := create_variant(210, '{"brew_temp": 90}'::JSONB,
                                 '{"casing": 12, "farsh": 14, "clip": 13}'::JSONB);
    IF v_variant2 <> v_variant THEN RAISE EXCEPTION 'Дедупликация варианта не работает'; END IF;

    -- спецификация: клипсы с количеством слота 2, фарш разворачивается своим составом
    SELECT quantity INTO v_qty FROM variant_bom(v_variant) WHERE slot_key = 'clip' AND lvl = 1;
    IF v_qty IS DISTINCT FROM 2 THEN RAISE EXCEPTION 'Количество клипс в спецификации не равно норме слота'; END IF;
    IF NOT EXISTS (SELECT 1 FROM variant_bom(v_variant) WHERE lvl = 0 AND component_id = 210) THEN
        RAISE EXCEPTION 'В спецификации нет корневого изделия';
    END IF;
    IF NOT EXISTS (SELECT 1 FROM variant_bom(v_variant) WHERE lvl = 2) THEN
        RAISE EXCEPTION 'Состав выбранного компонента не развёрнут в спецификации';
    END IF;

    -- ведомость материалов: клипсы 2 шт, стоимость партии посчитана
    SELECT total_quantity INTO v_qty FROM variant_materials(v_variant) WHERE component_id = 13;
    IF v_qty IS DISTINCT FROM 2 THEN RAISE EXCEPTION 'Ведомость материалов не учитывает количество слота'; END IF;
    IF NOT EXISTS (SELECT 1 FROM variant_materials(v_variant, 2) WHERE component_id = 12 AND total_cost = 70) THEN
        RAISE EXCEPTION 'Ведомость материалов не масштабируется на партию';
    END IF;

    -- 2. Вес батона = сумма весов выбранных компонентов (0.02 + 1.0 + 2*0.001 = 1.022 кг)
    v_context := configuration_context(210, '{"casing": 12, "farsh": 14, "clip": 13}'::JSONB);
    SELECT (eval_configuration_expression('{"total_weight": {}}'::JSONB, '{}'::JSONB, 210, '{}'::JSONB, 1, v_context))::NUMERIC
    INTO v_weight;
    IF v_weight IS DISTINCT FROM 1.022 THEN RAISE EXCEPTION 'Агрегат веса батона посчитан неверно: %', v_weight; END IF;

    -- 3. Несовместимые оболочка и клипсы: отчёт называет правило и конфликтующие позиции
    v_report := check_configuration_report(210, '{"brew_temp": 90}'::JSONB,
                                           '{"casing": 201, "farsh": 14, "clip": 13}'::JSONB);
    IF (v_report->>'valid')::BOOLEAN THEN RAISE EXCEPTION 'Несовместимая конфигурация прошла проверку'; END IF;
    SELECT value INTO v_issue FROM jsonb_array_elements(v_report->'issues')
    WHERE value->>'rule' = 'Совместимость оболочки и клипс';
    IF v_issue IS NULL THEN RAISE EXCEPTION 'Отчёт не содержит нарушенное правило совместимости'; END IF;
    SELECT array_agg(s->>'key') INTO v_slots FROM jsonb_array_elements(v_issue->'slots') s;
    IF NOT (v_slots @> ARRAY['casing', 'clip']) THEN RAISE EXCEPTION 'Отчёт не указывает конфликтующие компоненты'; END IF;
    IF btrim(v_issue->>'recommendation') = '' THEN RAISE EXCEPTION 'В отчёте нет рекомендации'; END IF;

    -- 4. Превышение температуры варки: оболочка выдерживает 100 °C, требуется 115 °C
    v_report := check_configuration_report(210, '{"brew_temp": 115}'::JSONB,
                                           '{"casing": 12, "farsh": 14, "clip": 13}'::JSONB);
    IF (v_report->>'valid')::BOOLEAN THEN RAISE EXCEPTION 'Правило термостойкости оболочки не сработало'; END IF;

    -- 5. Не выбрана обязательная позиция и не заполнен обязательный параметр
    v_report := check_configuration_report(210, '{}'::JSONB, '{"casing": 12, "farsh": 14}'::JSONB);
    IF (v_report->>'valid')::BOOLEAN THEN RAISE EXCEPTION 'Пустая конфигурация прошла проверку'; END IF;
    IF NOT EXISTS (SELECT 1 FROM jsonb_array_elements(v_report->'issues') WHERE value->>'kind' = 'slot' AND value->>'slot' = 'clip') THEN
        RAISE EXCEPTION 'Отчёт не сообщает о невыбранной обязательной позиции';
    END IF;
    IF NOT EXISTS (SELECT 1 FROM jsonb_array_elements(v_report->'issues') WHERE value->>'kind' = 'parameter' AND value->>'param' = 'brew_temp') THEN
        RAISE EXCEPTION 'Отчёт не сообщает о незаполненном обязательном параметре';
    END IF;

    -- оболочка из базового класса без переопределения и без специй проходит
    v_report := check_configuration_report(210, '{"brew_temp": 75}'::JSONB,
                                           '{"casing": 201, "farsh": 14, "clip": 202}'::JSONB);
    IF NOT (v_report->>'valid')::BOOLEAN THEN
        RAISE EXCEPTION 'Натуральная оболочка Ø45 без специй и упаковки должна проходить: %', v_report->'issues';
    END IF;

    -- 6. Компонент не того класса
    BEGIN
        PERFORM create_variant(210, '{"brew_temp": 90}'::JSONB,
                               '{"casing": 14, "farsh": 14, "clip": 13}'::JSONB);
        RAISE EXCEPTION 'Компонент чужого класса ошибочно принят';
    EXCEPTION WHEN raise_exception THEN
        IF SQLERRM NOT LIKE '%не относится к классу%' THEN RAISE; END IF;
    END;

    -- 7. Компонент без обязательного параметра класса
    INSERT INTO product (classifier_node_id, name, price, supplier, weight_gram, product_type_code, unit_id)
    VALUES (102, 'Клипса без параметров', 100, 'Тест', 1000, 'purchased', 12)
    RETURNING id INTO v_temp_product;
    v_report := check_configuration_report(210, '{"brew_temp": 90}'::JSONB,
                                           jsonb_build_object('casing', 12, 'farsh', 14, 'clip', v_temp_product));
    IF NOT EXISTS (SELECT 1 FROM jsonb_array_elements(v_report->'issues')
                   WHERE value->>'kind' = 'component' AND value->>'message' LIKE '%не заполнены обязательные параметры%') THEN
        RAISE EXCEPTION 'Базовая проверка компонента на соответствие классу не работает';
    END IF;

    -- 8. Переопределение параметра в дочернем классе
    -- значение под родительским определением запрещено (действует переопределение)
    BEGIN
        INSERT INTO product_parameter_value (product_id, parameter_definition_id, value_real)
        VALUES (12, 100, 0.02);
        RAISE EXCEPTION 'Значение под родительским параметром ошибочно разрешено';
    EXCEPTION WHEN raise_exception THEN
        IF SQLERRM NOT LIKE '%переопределён%' THEN RAISE; END IF;
    END;
    -- значение вне суженного диапазона переопределения
    BEGIN
        UPDATE product_parameter_value SET value_real = 2.0
        WHERE product_id = 12 AND parameter_definition_id = 106;
        RAISE EXCEPTION 'Значение вне суженного диапазона ошибочно разрешено';
    EXCEPTION WHEN raise_exception THEN
        IF SQLERRM NOT LIKE '%диапазоне%' THEN RAISE; END IF;
    END;
    -- расширение диапазона переопределения запрещено
    BEGIN
        UPDATE parameter_numeric_constraint SET min_value = 0.0005, max_value = 60
        WHERE parameter_definition_id = 106;
        RAISE EXCEPTION 'Расширение диапазона переопределения ошибочно разрешено';
    EXCEPTION WHEN raise_exception THEN
        IF SQLERRM NOT LIKE '%внутри родительского%' THEN RAISE; END IF;
    END;
    -- сужение перечисления: полиамидной оболочке недоступна натуральная
    BEGIN
        UPDATE product_parameter_value SET value_enum_id = (
            SELECT id FROM enum_value WHERE enum_definition_id = 3 AND value_str = 'Натуральная'
        )
        WHERE product_id = 12 AND parameter_definition_id = 107;
        RAISE EXCEPTION 'Значение перечисления вне суженного набора ошибочно разрешено';
    EXCEPTION WHEN raise_exception THEN
        IF SQLERRM NOT LIKE '%Недопустимое значение перечисления%' THEN RAISE; END IF;
    END;

    -- 9. Правила по умолчанию лежат в библиотеке
    IF (SELECT count(*) FROM configuration_default_rule) < 2 THEN
        RAISE EXCEPTION 'Библиотека правил по умолчанию пуста';
    END IF;

    -- 10. null в опциональной позиции = «не выбрано»: вариант совпадает с вариантом без неё
    v_variant2 := create_variant(210, '{"brew_temp": 90}'::JSONB,
                                 '{"casing": 12, "farsh": 14, "clip": 13, "spices": null}'::JSONB);
    IF v_variant2 IS DISTINCT FROM v_variant THEN
        RAISE EXCEPTION 'null опционального слота должен давать тот же вариант, что и отсутствие слота';
    END IF;

    -- 11. Смена типа базового параметра, у которого есть переопределения, запрещена
    BEGIN
        UPDATE parameter_definition SET value_type = 'int' WHERE id = 100;
        RAISE EXCEPTION 'Смена типа базового параметра с переопределениями ошибочно разрешена';
    EXCEPTION WHEN raise_exception THEN
        IF SQLERRM NOT LIKE '%Нельзя изменить имя, тип или ЕИ%' THEN RAISE; END IF;
    END;

    -- 12. Сужение родительского диапазона ниже дочернего переопределения запрещено
    BEGIN
        UPDATE parameter_numeric_constraint SET max_value = 0.04 WHERE parameter_definition_id = 100;
        RAISE EXCEPTION 'Сужение родителя ниже дочернего диапазона ошибочно разрешено';
    EXCEPTION WHEN raise_exception THEN
        IF SQLERRM NOT LIKE '%внутри родительского%' THEN RAISE; END IF;
    END;

    -- 13. Сужение родительского набора перечисления ниже дочернего запрещено
    INSERT INTO parameter_enum_allowed (parameter_definition_id, enum_value_id)
    SELECT 107, id FROM enum_value WHERE enum_definition_id = 3 AND value_str = 'Натуральная';
    BEGIN
        INSERT INTO parameter_enum_allowed (parameter_definition_id, enum_value_id)
        SELECT 101, id FROM enum_value WHERE enum_definition_id = 3 AND value_str = 'Натуральная';
        RAISE EXCEPTION 'Сужение родительского перечисления ниже дочернего набора ошибочно разрешено';
    EXCEPTION WHEN raise_exception THEN
        IF SQLERRM NOT LIKE '%подмножеством%' THEN RAISE; END IF;
    END;

    -- 14. Аргументы правила нормализованы в FUN_COMP1/ARG_FUN1
    SELECT f.id INTO v_fun FROM constraint_function f
    WHERE f.source = 'rule' AND f.product_id = 210 AND f.name = 'Совместимость оболочки и клипс';
    IF v_fun IS NULL THEN RAISE EXCEPTION 'Правило не попало в FUN_COMP1'; END IF;
    IF (SELECT count(*) FROM constraint_argument WHERE function_id = v_fun) <> 2 THEN
        RAISE EXCEPTION 'ARG_FUN1: ожидалось два аргумента правила';
    END IF;
    IF NOT EXISTS (SELECT 1 FROM constraint_argument
                   WHERE function_id = v_fun AND argument_kind = 'slot_param'
                     AND slot_key = 'casing' AND parameter_definition_id = 103) THEN
        RAISE EXCEPTION 'ARG_FUN1: не сохранена ссылка на параметр позиции casing';
    END IF;
    IF NOT EXISTS (SELECT 1 FROM constraint_function WHERE source = 'default_rule') THEN
        RAISE EXCEPTION 'Правила по умолчанию не попали в FUN_COMP1';
    END IF;

    -- 15. Константы типизированы в CONST111
    SELECT f.id INTO v_fun FROM constraint_function f
    WHERE f.source = 'rule' AND f.product_id = 210 AND f.name = 'Доля фарша в батоне';
    IF NOT EXISTS (SELECT 1 FROM constraint_constant
                   WHERE function_id = v_fun AND value_type = 'real' AND value_real = 0.8) THEN
        RAISE EXCEPTION 'CONST111: числовая константа не сохранена';
    END IF;
    IF NOT EXISTS (SELECT 1 FROM constraint_argument
                   WHERE function_id = v_fun AND argument_kind = 'total_weight') THEN
        RAISE EXCEPTION 'ARG_FUN1: агрегат веса сборки не сохранён как аргумент';
    END IF;
    SELECT f.id INTO v_fun FROM constraint_function f
    WHERE f.source = 'rule' AND f.product_id = 210 AND f.name = 'Материал оболочки';
    IF NOT EXISTS (SELECT 1 FROM constraint_constant
                   WHERE function_id = v_fun AND value_type = 'list'
                     AND value_list @> '["Полиамид"]'::JSONB) THEN
        RAISE EXCEPTION 'CONST111: список значений не сохранён';
    END IF;

    -- 16. Изменение выражения пересобирает аргументы
    UPDATE configuration_rule
    SET expression = '{"op":"gt","args":[{"slot_param":{"slot":"spices","param_id":100}},{"const":0.05}]}'::JSONB
    WHERE product_id = 210 AND name = 'Доля фарша в батоне';
    SELECT f.id INTO v_fun FROM constraint_function f
    WHERE f.source = 'rule' AND f.product_id = 210 AND f.name = 'Доля фарша в батоне';
    IF (SELECT count(*) FROM constraint_argument WHERE function_id = v_fun) <> 2 THEN
        RAISE EXCEPTION 'ARG_FUN1: аргументы не пересобраны после изменения правила';
    END IF;
    IF EXISTS (SELECT 1 FROM constraint_argument WHERE function_id = v_fun AND slot_key = 'farsh') THEN
        RAISE EXCEPTION 'ARG_FUN1: остались аргументы старого выражения';
    END IF;

    -- 17. Функция библиотеки хранится в FUN_COMP1 вместе с формальным аргументом
    INSERT INTO configuration_function (name, arguments, return_type, expression)
    VALUES ('Тест: доля в процентах', '[{"name":"x","type":"number"}]'::JSONB, 'boolean',
            '{"op":"gte","args":[{"arg":"x"},{"const":10}]}'::JSONB)
    RETURNING id INTO v_fn;
    IF NOT EXISTS (SELECT 1 FROM constraint_function
                   WHERE source = 'function' AND source_id = v_fn AND return_type = 'boolean') THEN
        RAISE EXCEPTION 'Функция библиотеки не попала в FUN_COMP1';
    END IF;
    IF NOT EXISTS (SELECT 1 FROM constraint_argument a
                   JOIN constraint_function f ON f.id = a.function_id
                   WHERE f.source = 'function' AND f.source_id = v_fn
                     AND a.argument_kind = 'arg' AND a.param_key = 'x') THEN
        RAISE EXCEPTION 'ARG_FUN1: формальный аргумент функции не сохранён';
    END IF;

    -- 18. Удаление правила очищает FUN_COMP1/ARG_FUN1
    DELETE FROM configuration_rule WHERE product_id = 210 AND name = 'Материал оболочки';
    IF EXISTS (SELECT 1 FROM constraint_function
               WHERE source = 'rule' AND product_id = 210 AND name = 'Материал оболочки') THEN
        RAISE EXCEPTION 'Удаление правила не очистило FUN_COMP1';
    END IF;
END $$;
ROLLBACK;
