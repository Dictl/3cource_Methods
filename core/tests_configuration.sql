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
BEGIN
    -- 1. Корректная конфигурация: рама карбон + колёса 27.5 + вилка 27.5, трансмиссия не выбрана
    v_variant := create_variant(210, '{"load_max": 120}'::JSONB,
                                '{"frame": 200, "wheels": 202, "fork": 204}'::JSONB);
    IF v_variant IS NULL THEN RAISE EXCEPTION 'Вариант не создан'; END IF;

    -- повторный вызов с тем же составом возвращает тот же вариант
    v_variant2 := create_variant(210, '{"load_max": 120}'::JSONB,
                                 '{"frame": 200, "wheels": 202, "fork": 204}'::JSONB);
    IF v_variant2 <> v_variant THEN RAISE EXCEPTION 'Дедупликация варианта не работает'; END IF;

    -- спецификация: колёса с количеством слота 2, корень — типовое изделие
    SELECT quantity INTO v_qty FROM variant_bom(v_variant) WHERE slot_key = 'wheels' AND lvl = 1;
    IF v_qty IS DISTINCT FROM 2 THEN RAISE EXCEPTION 'Количество колёс в спецификации не равно норме слота'; END IF;
    IF NOT EXISTS (SELECT 1 FROM variant_bom(v_variant) WHERE lvl = 0 AND component_id = 210) THEN
        RAISE EXCEPTION 'В спецификации нет корневого изделия';
    END IF;

    -- ведомость материалов: колёса 2 шт, рама 1 шт, стоимость посчитана
    SELECT total_quantity INTO v_qty FROM variant_materials(v_variant) WHERE component_id = 202;
    IF v_qty IS DISTINCT FROM 2 THEN RAISE EXCEPTION 'Ведомость материалов не учитывает количество слота'; END IF;
    IF NOT EXISTS (SELECT 1 FROM variant_materials(v_variant, 2) WHERE component_id = 200 AND total_cost = 24000) THEN
        RAISE EXCEPTION 'Ведомость материалов не масштабируется на партию';
    END IF;

    -- 2. Вес велосипеда = сумма весов выбранных компонентов (1.2 + 2*1.9 + 1.6 = 6.6 кг)
    v_context := configuration_context(210, '{"frame": 200, "wheels": 202, "fork": 204}'::JSONB);
    SELECT (eval_configuration_expression('{"total_weight": {}}'::JSONB, '{}'::JSONB, 210, '{}'::JSONB, 1, v_context))::NUMERIC
    INTO v_weight;
    IF v_weight IS DISTINCT FROM 6.6 THEN RAISE EXCEPTION 'Агрегат веса велосипеда посчитан неверно: %', v_weight; END IF;

    -- 3. Несовместимые колесо и вилка: отчёт называет правило и конфликтующие позиции
    v_report := check_configuration_report(210, '{"load_max": 120}'::JSONB,
                                           '{"frame": 200, "wheels": 203, "fork": 204}'::JSONB);
    IF (v_report->>'valid')::BOOLEAN THEN RAISE EXCEPTION 'Несовместимая конфигурация прошла проверку'; END IF;
    SELECT value INTO v_issue FROM jsonb_array_elements(v_report->'issues')
    WHERE value->>'rule' = 'Совместимость колеса и вилки';
    IF v_issue IS NULL THEN RAISE EXCEPTION 'Отчёт не содержит нарушенное правило совместимости'; END IF;
    SELECT array_agg(s->>'key') INTO v_slots FROM jsonb_array_elements(v_issue->'slots') s;
    IF NOT (v_slots @> ARRAY['wheels', 'fork']) THEN RAISE EXCEPTION 'Отчёт не указывает конфликтующие компоненты'; END IF;
    IF btrim(v_issue->>'recommendation') = '' THEN RAISE EXCEPTION 'В отчёте нет рекомендации'; END IF;

    -- 4. Превышение требуемой нагрузки: рама 120 кг < требуемых 200 кг
    v_report := check_configuration_report(210, '{"load_max": 200}'::JSONB,
                                           '{"frame": 200, "wheels": 202, "fork": 204}'::JSONB);
    IF (v_report->>'valid')::BOOLEAN THEN RAISE EXCEPTION 'Правило нагрузки рамы не сработало'; END IF;

    -- 5. Не выбрана обязательная позиция и не заполнен обязательный параметр
    v_report := check_configuration_report(210, '{}'::JSONB, '{"frame": 200, "wheels": 202}'::JSONB);
    IF (v_report->>'valid')::BOOLEAN THEN RAISE EXCEPTION 'Пустая конфигурация прошла проверку'; END IF;
    IF NOT EXISTS (SELECT 1 FROM jsonb_array_elements(v_report->'issues') WHERE value->>'kind' = 'slot' AND value->>'slot' = 'fork') THEN
        RAISE EXCEPTION 'Отчёт не сообщает о невыбранной обязательной позиции';
    END IF;
    IF NOT EXISTS (SELECT 1 FROM jsonb_array_elements(v_report->'issues') WHERE value->>'kind' = 'parameter' AND value->>'param' = 'load_max') THEN
        RAISE EXCEPTION 'Отчёт не сообщает о незаполненном обязательном параметре';
    END IF;

    -- опциональные параметр и позиция не обязательны
    v_report := check_configuration_report(210, '{"load_max": 120}'::JSONB,
                                           '{"frame": 201, "wheels": 202, "fork": 204}'::JSONB);
    IF NOT (v_report->>'valid')::BOOLEAN THEN
        RAISE EXCEPTION 'Алюминиевая рама без трансмиссии и цвета должна проходить: %', v_report->'issues';
    END IF;

    -- 6. Компонент не того класса
    BEGIN
        PERFORM create_variant(210, '{"load_max": 120}'::JSONB,
                               '{"frame": 202, "wheels": 202, "fork": 204}'::JSONB);
        RAISE EXCEPTION 'Компонент чужого класса ошибочно принят';
    EXCEPTION WHEN raise_exception THEN
        IF SQLERRM NOT LIKE '%не относится к классу%' THEN RAISE; END IF;
    END;

    -- 7. Компонент без обязательного параметра класса
    INSERT INTO product (classifier_node_id, name, price, supplier, weight_gram, product_type_code, unit_id)
    VALUES (112, 'Колесо без параметров', 100, 'Тест', 1000, 'purchased', 12)
    RETURNING id INTO v_temp_product;
    v_report := check_configuration_report(210, '{"load_max": 120}'::JSONB,
                                           jsonb_build_object('frame', 200, 'wheels', v_temp_product, 'fork', 204));
    IF NOT EXISTS (SELECT 1 FROM jsonb_array_elements(v_report->'issues')
                   WHERE value->>'kind' = 'component' AND value->>'message' LIKE '%не заполнены обязательные параметры%') THEN
        RAISE EXCEPTION 'Базовая проверка компонента на соответствие классу не работает';
    END IF;

    -- 8. Переопределение параметра в дочернем классе
    -- значение под родительским определением запрещено (действует переопределение)
    BEGIN
        INSERT INTO product_parameter_value (product_id, parameter_definition_id, value_real)
        VALUES (200, 100, 1.2);
        RAISE EXCEPTION 'Значение под родительским параметром ошибочно разрешено';
    EXCEPTION WHEN raise_exception THEN
        IF SQLERRM NOT LIKE '%переопределён%' THEN RAISE; END IF;
    END;
    -- значение вне суженного диапазона переопределения
    BEGIN
        UPDATE product_parameter_value SET value_real = 2.0
        WHERE product_id = 200 AND parameter_definition_id = 106;
        RAISE EXCEPTION 'Значение вне суженного диапазона ошибочно разрешено';
    EXCEPTION WHEN raise_exception THEN
        IF SQLERRM NOT LIKE '%диапазоне%' THEN RAISE; END IF;
    END;
    -- расширение диапазона переопределения запрещено
    BEGIN
        UPDATE parameter_numeric_constraint SET min_value = 0.05, max_value = 60
        WHERE parameter_definition_id = 106;
        RAISE EXCEPTION 'Расширение диапазона переопределения ошибочно разрешено';
    EXCEPTION WHEN raise_exception THEN
        IF SQLERRM NOT LIKE '%внутри родительского%' THEN RAISE; END IF;
    END;
    -- сужение перечисления: карбоновой раме недоступен алюминий
    BEGIN
        UPDATE product_parameter_value SET value_enum_id = 101
        WHERE product_id = 200 AND parameter_definition_id = 107;
        RAISE EXCEPTION 'Значение перечисления вне суженного набора ошибочно разрешено';
    EXCEPTION WHEN raise_exception THEN
        IF SQLERRM NOT LIKE '%Недопустимое значение перечисления%' THEN RAISE; END IF;
    END;

    -- 9. Правила по умолчанию лежат в библиотеке
    IF (SELECT count(*) FROM configuration_default_rule) < 2 THEN
        RAISE EXCEPTION 'Библиотека правил по умолчанию пуста';
    END IF;

    -- 10. null в опциональной позиции = «не выбрано»: вариант совпадает с вариантом без неё
    v_variant2 := create_variant(210, '{"load_max": 120}'::JSONB,
                                 '{"frame": 200, "wheels": 202, "fork": 204, "transmission": null}'::JSONB);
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
        UPDATE parameter_numeric_constraint SET max_value = 1.0 WHERE parameter_definition_id = 100;
        RAISE EXCEPTION 'Сужение родителя ниже дочернего диапазона ошибочно разрешено';
    EXCEPTION WHEN raise_exception THEN
        IF SQLERRM NOT LIKE '%внутри родительского%' THEN RAISE; END IF;
    END;

    -- 13. Сужение родительского набора перечисления ниже дочернего запрещено
    INSERT INTO parameter_enum_allowed (parameter_definition_id, enum_value_id) VALUES (107, 101);
    BEGIN
        INSERT INTO parameter_enum_allowed (parameter_definition_id, enum_value_id) VALUES (101, 100);
        RAISE EXCEPTION 'Сужение родительского перечисления ниже дочернего набора ошибочно разрешено';
    EXCEPTION WHEN raise_exception THEN
        IF SQLERRM NOT LIKE '%подмножеством%' THEN RAISE; END IF;
    END;
END $$;
ROLLBACK;
