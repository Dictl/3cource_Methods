-- =====================================================
-- 1. Базовые таблицы (классификатор, продукты и т.д.)
-- =====================================================

CREATE TABLE IF NOT EXISTS classifier_node (
    id          SERIAL PRIMARY KEY,
    parent_id   INTEGER REFERENCES classifier_node(id) ON DELETE RESTRICT,
    name        TEXT NOT NULL UNIQUE,
    unit        TEXT,
    sort_order  INTEGER NOT NULL DEFAULT 0
);

CREATE TABLE IF NOT EXISTS product (
    id                  SERIAL PRIMARY KEY,
    classifier_node_id  INTEGER NOT NULL REFERENCES classifier_node(id) ON DELETE RESTRICT,
    sku                 VARCHAR(100) UNIQUE,
    name                TEXT NOT NULL,
    created_at          TIMESTAMP DEFAULT NOW(),
    price               INTEGER NOT NULL,
    supplier            TEXT NOT NULL,
    weight_gram         INTEGER NOT NULL
);

CREATE TABLE IF NOT EXISTS enum_definition (
    id                  SERIAL PRIMARY KEY,
    classifier_node_id  INTEGER NOT NULL UNIQUE REFERENCES classifier_node(id) ON DELETE CASCADE,
    description         TEXT
);

CREATE TABLE IF NOT EXISTS enum_value (
    id                  SERIAL PRIMARY KEY,
    enum_definition_id  INTEGER NOT NULL REFERENCES enum_definition(id) ON DELETE CASCADE,
    value_str           TEXT,
    value_int           INTEGER,
    value_real          FLOAT,
    sort_order          INTEGER NOT NULL DEFAULT 0
);

CREATE TABLE IF NOT EXISTS product_attribute_value (
    id                  SERIAL PRIMARY KEY,
    product_id          INTEGER NOT NULL REFERENCES product(id) ON DELETE CASCADE,
    enum_value_id       INTEGER REFERENCES enum_value(id) ON DELETE CASCADE
);

-- =====================================================
-- 2. Единицы измерения
-- =====================================================

CREATE TABLE IF NOT EXISTS unit_dimension (
    id   SERIAL      PRIMARY KEY,
    name VARCHAR(64) NOT NULL UNIQUE
);

CREATE TABLE IF NOT EXISTS unit (
    id              SERIAL        PRIMARY KEY,
    dimension_id    INTEGER       NOT NULL REFERENCES unit_dimension(id) ON DELETE CASCADE,
    name            VARCHAR(64)   NOT NULL,
    symbol          VARCHAR(16)   NOT NULL UNIQUE,
    to_base_factor  NUMERIC(20,8) NOT NULL DEFAULT 1,
    to_base_offset  NUMERIC(20,8) NOT NULL DEFAULT 0
);

-- =====================================================
-- 3. Параметры изделий
-- =====================================================

CREATE TABLE IF NOT EXISTS parameter_definition (
    id                   SERIAL       PRIMARY KEY,
    classifier_node_id   INTEGER      NOT NULL REFERENCES classifier_node(id) ON DELETE RESTRICT,
    name                 VARCHAR(128) NOT NULL,
    unit_id              INTEGER      REFERENCES unit(id),
    value_type           VARCHAR(8)   NOT NULL CHECK (value_type IN ('str','int','real','enum')),
    sort_order           INTEGER      NOT NULL DEFAULT 0,

    UNIQUE (classifier_node_id, name)
);

-- =====================================================
-- 4. Значения параметров для продуктов
-- =====================================================

CREATE TABLE IF NOT EXISTS product_parameter_value (
    id                      SERIAL   PRIMARY KEY,
    product_id              INTEGER  NOT NULL REFERENCES product(id) ON DELETE CASCADE,
    parameter_definition_id INTEGER  NOT NULL REFERENCES parameter_definition(id) ON DELETE RESTRICT,
    value_str               TEXT,
    value_int               INTEGER,
    value_real              NUMERIC(12,4),
    value_enum_id           INTEGER  REFERENCES enum_value(id),
    UNIQUE (product_id, parameter_definition_id),
    CONSTRAINT chk_has_value CHECK (
        value_str IS NOT NULL OR
        value_int IS NOT NULL OR
        value_real IS NOT NULL OR
        value_enum_id IS NOT NULL
    )
);

-- =====================================================
-- 5. Ограничения на численные параметры (min/max)
-- =====================================================

CREATE TABLE IF NOT EXISTS parameter_numeric_constraint (
    parameter_definition_id INTEGER PRIMARY KEY REFERENCES parameter_definition(id) ON DELETE CASCADE,
    min_value               NUMERIC(20,6) NOT NULL,
    max_value               NUMERIC(20,6) NOT NULL,
    check (min_value <= max_value)
);

-- Триггерная функция проверки численного значения (приводит int к real и проверяет ограничение)
CREATE OR REPLACE FUNCTION check_numeric_constraint()
RETURNS TRIGGER AS $$
DECLARE
    v_min NUMERIC;
    v_max NUMERIC;
    v_val NUMERIC;
BEGIN
    -- Если значение не числовое, пропускаем
    IF NEW.value_int IS NULL AND NEW.value_real IS NULL THEN
        RETURN NEW;
    END IF;

    -- Получаем ограничения для данного параметра
    SELECT min_value, max_value INTO v_min, v_max
    FROM parameter_numeric_constraint
    WHERE parameter_definition_id = NEW.parameter_definition_id;

    IF FOUND THEN
        -- Приводим значение к NUMERIC
        v_val := COALESCE(NEW.value_int, NEW.value_real);
        IF v_val < v_min OR v_val > v_max THEN
            RAISE EXCEPTION 'Значение параметра % должно быть в диапазоне [%, %]',
                            NEW.parameter_definition_id, v_min, v_max;
        END IF;
    END IF;

    RETURN NEW;
END;
$$ LANGUAGE plpgsql;

CREATE OR REPLACE TRIGGER trg_check_numeric_constraint
BEFORE INSERT OR UPDATE ON product_parameter_value
FOR EACH ROW
EXECUTE FUNCTION check_numeric_constraint();

-- =====================================================
-- 6. Наследование параметров (представление, учитывающее иерархию)
-- =====================================================

-- Представление, возвращающее для каждого узла все параметры (свои + унаследованные от родителей)
CREATE OR REPLACE VIEW v_inherited_parameters AS
WITH RECURSIVE node_ancestors AS (
    -- Базовый случай: узел сам за себя
    SELECT
        cn.id AS node_id,
        cn.id AS ancestor_id,
        0 AS depth
    FROM classifier_node cn

    UNION ALL

    -- Поднимаемся вверх по родителям
    SELECT
        na.node_id,
        cn.parent_id AS ancestor_id,
        na.depth + 1
    FROM node_ancestors na
    JOIN classifier_node cn ON cn.id = na.ancestor_id
    WHERE cn.parent_id IS NOT NULL
)
SELECT DISTINCT
    na.node_id AS classifier_node_id,
    pd.id AS parameter_definition_id,
    pd.name,
    pd.unit_id,
    pd.value_type,
    pd.sort_order,
    na.ancestor_id AS defined_at_node_id  -- на каком узле определён параметр (для справки)
FROM node_ancestors na
JOIN parameter_definition pd ON pd.classifier_node_id = na.ancestor_id
ORDER BY na.node_id, pd.sort_order;

-- Триггер на запрет дублирования имён параметров в цепочке наследования.
-- Дубль внутри того же узла ловит UNIQUE (classifier_node_id, name), поэтому сиды с ON CONFLICT можно перезапускать
CREATE OR REPLACE FUNCTION prevent_duplicate_inherited_param()
RETURNS TRIGGER AS $$
BEGIN
    IF EXISTS (
        SELECT 1 FROM v_inherited_parameters
        WHERE classifier_node_id = NEW.classifier_node_id
          AND name = NEW.name
          AND parameter_definition_id != NEW.id
          AND defined_at_node_id != NEW.classifier_node_id
    ) THEN
        RAISE EXCEPTION 'Параметр с именем "%" уже существует для этого узла или унаследован от родителя', NEW.name;
    END IF;
    RETURN NEW;
END;
$$ LANGUAGE plpgsql;

CREATE OR REPLACE TRIGGER trg_prevent_duplicate_inherited_param
BEFORE INSERT OR UPDATE ON parameter_definition
FOR EACH ROW
EXECUTE FUNCTION prevent_duplicate_inherited_param();

-- =====================================================
-- 7. Агрегаты параметров (с учётом наследования)
-- =====================================================

-- Представление реального времени
CREATE OR REPLACE VIEW v_parameter_aggregates AS
WITH RECURSIVE node_descendants AS (
    SELECT id AS ancestor_id, id AS descendant_id FROM classifier_node
    UNION ALL
    SELECT nd.ancestor_id, cn.id
    FROM node_descendants nd
    JOIN classifier_node cn ON cn.parent_id = nd.descendant_id
),
-- сначала получаем уникальные (продукт, параметр, значение) без дублирования
product_param_values AS (
    SELECT DISTINCT
        p.id AS product_id,
        p.classifier_node_id AS product_node_id,
        pd.id AS parameter_definition_id,
        pd.name AS param_name,
        pd.value_type,
        ppv.value_int,
        ppv.value_real,
        ppv.value_str,
        ppv.value_enum_id
    FROM product p
    JOIN v_inherited_parameters ip ON ip.classifier_node_id = p.classifier_node_id
    JOIN parameter_definition pd ON pd.id = ip.parameter_definition_id
    LEFT JOIN product_parameter_value ppv
        ON ppv.product_id = p.id AND ppv.parameter_definition_id = pd.id
)
SELECT
    nd.ancestor_id AS classifier_node_id,
    ppv.parameter_definition_id,
    ppv.param_name,
    ppv.value_type,
    COUNT(DISTINCT ppv.product_id) AS total_products,
    COUNT(CASE WHEN (ppv.value_int IS NOT NULL OR ppv.value_real IS NOT NULL OR ppv.value_str IS NOT NULL OR ppv.value_enum_id IS NOT NULL) THEN 1 END) AS filled_count,
    AVG(CASE WHEN ppv.value_type IN ('int','real') THEN COALESCE(ppv.value_int, ppv.value_real) END) AS avg_numeric,
    MIN(CASE WHEN ppv.value_type IN ('int','real') THEN COALESCE(ppv.value_int, ppv.value_real) END) AS min_numeric,
    MAX(CASE WHEN ppv.value_type IN ('int','real') THEN COALESCE(ppv.value_int, ppv.value_real) END) AS max_numeric,
    SUM(CASE WHEN ppv.value_type IN ('int','real') THEN COALESCE(ppv.value_int, ppv.value_real) END) AS sum_numeric
FROM product_param_values ppv
JOIN node_descendants nd ON nd.descendant_id = ppv.product_node_id
GROUP BY nd.ancestor_id, ppv.parameter_definition_id, ppv.param_name, ppv.value_type
ORDER BY nd.ancestor_id, ppv.param_name;

-- Создаём материализованное представление
CREATE MATERIALIZED VIEW IF NOT EXISTS mv_parameter_aggregates AS
SELECT * FROM v_parameter_aggregates;

-- Уникальный индекс для быстрого обновления
CREATE UNIQUE INDEX IF NOT EXISTS mv_parameter_aggregates_pk ON mv_parameter_aggregates (classifier_node_id, parameter_definition_id);

-- Обновляем данные
REFRESH MATERIALIZED VIEW mv_parameter_aggregates;

-- Функция обновления материализованного представления
CREATE OR REPLACE FUNCTION refresh_aggregates()
RETURNS void
LANGUAGE plpgsql AS $$
BEGIN
    REFRESH MATERIALIZED VIEW CONCURRENTLY mv_parameter_aggregates;
    RAISE NOTICE 'Агрегаты обновлены в %', NOW();
END;
$$;

-- для автоматического обновления
/*
CREATE OR REPLACE FUNCTION trigger_refresh_aggregates()
RETURNS TRIGGER LANGUAGE plpgsql AS $$
BEGIN
    PERFORM refresh_aggregates();
    RETURN NULL;
END;
$$;

CREATE OR REPLACE TRIGGER refresh_aggregates_on_change
AFTER INSERT OR UPDATE OR DELETE ON product_parameter_value
EXECUTE FUNCTION trigger_refresh_aggregates();
*/

CREATE OR REPLACE FUNCTION check_parameter_belongs_to_product_class()
RETURNS TRIGGER AS $$
DECLARE
    v_product_node_id INTEGER;
    v_param_node_id   INTEGER;
BEGIN
    SELECT classifier_node_id INTO v_product_node_id
    FROM product WHERE id = NEW.product_id;

    SELECT classifier_node_id INTO v_param_node_id
    FROM parameter_definition WHERE id = NEW.parameter_definition_id;

    -- проверяем что v_param_node_id является предком или равен v_product_node_id
    IF NOT EXISTS (
        WITH RECURSIVE ancestors AS (
            SELECT id, parent_id FROM classifier_node WHERE id = v_product_node_id
            UNION ALL
            SELECT cn.id, cn.parent_id
            FROM classifier_node cn
            JOIN ancestors a ON cn.id = a.parent_id
        )
        SELECT 1 FROM ancestors WHERE id = v_param_node_id
    ) THEN
        RAISE EXCEPTION
            'Параметр (node_id=%) не принадлежит классу продукта (node_id=%)',
            v_param_node_id, v_product_node_id;
    END IF;

    RETURN NEW;
END;
$$ LANGUAGE plpgsql;

CREATE OR REPLACE TRIGGER trg_check_parameter_belongs
BEFORE INSERT OR UPDATE ON product_parameter_value
FOR EACH ROW
EXECUTE FUNCTION check_parameter_belongs_to_product_class();

-- =====================================================
-- 8. Начальные данные
-- =====================================================

-- Сиды вставляют явные id, а сервис выдаёт id как MAX(id) + 1,
-- поэтому SERIAL-последовательности отстают. Подтягиваем их к MAX(id) во всех таблицах схемы.
CREATE OR REPLACE FUNCTION sync_id_sequences()
RETURNS void AS $$
DECLARE
    v_table TEXT;
BEGIN
    FOR v_table IN
        SELECT table_name
        FROM information_schema.columns
        WHERE table_schema = current_schema()
          AND column_name = 'id'
          AND column_default LIKE 'nextval(%'
    LOOP
        EXECUTE format(
            'SELECT setval(pg_get_serial_sequence(%L, ''id''), COALESCE(MAX(id), 0) + 1, FALSE) FROM %I',
            quote_ident(v_table), v_table
        );
    END LOOP;
END;
$$ LANGUAGE plpgsql;

SELECT sync_id_sequences();

INSERT INTO classifier_node (id, parent_id, name, unit, sort_order) VALUES
(1, NULL, 'Колбасное изделие', 'грамм', 0),
(2, 1, 'Варёные',  'грамм', 1),
(3, 1, 'Копчёные',  'грамм', 2),
(4, 1, 'Цельномышечные',  'грамм', 3),
(5, 2, 'Варёная колбаса',  'грамм', 1),
(6, 2, 'Ливерные продукты',  'грамм', 2),
(7, 3, 'Варёно-копчёные',  'грамм', 1),
(8, 3, 'Полу-копчёные',  'грамм', 2),
(9, 3, 'Сырокопчёные',  'грамм', 3),
(10, 4, 'Ветчина',  'грамм', 1),
(11, 4, 'Карбонат',  'грамм', 2),
(12, 5, 'Высшего сорта',  'грамм', 1),
(13, 5, 'Сосиски/сардельки',  'грамм', 2),
(14, 5, 'Зельц',  'грамм', 3),
(15, 6, 'Ливерная колбаса',  'грамм', 1),
(16, 6, 'Паштет',  'грамм', 2),
(17, 9, 'Салями',  'грамм', 1),
(18, 9, 'Чоризо',  'грамм', 2),
(19, 10, 'Ветчина варёная',  'грамм', 1),
(20, 10, 'Буженина',  'грамм', 2)
ON CONFLICT (id) DO NOTHING;

INSERT INTO product (id, classifier_node_id, sku, name, price, supplier, weight_gram) VALUES
(1, 12, 'Колбаса варёная Клинский Докторская категория А', 'Колбаса докторская Клинская', 499, 'ОАО «Мясокомбинат Клинский»', 400),
(2, 12, '«Докторская» ГОСТ, колбаса вареная в целлофане', 'Колбаса варёная', 1238, '«Окраина»', 1150),
(3, 12, '«Любительская» ГОСТ, колбаса вареная', 'Колбаса варёная', 158, '«Раменский деликатес»', 200),
(4, 15, 'Колбаса ливерная «Ближние Горки» Яичная ГОСТ', 'Колбаса ливерная «Ближние Горки» Яичная', 139, 'ОАО «Мясокомбинат Клинский»', 300),
(5, 15, 'Колбаса «Атяшево» Ливерная Печеночная', 'Колбаса ливерная печеночная', 100, '«Атяшево»', 250),
(6, 15, 'Колбаса ливерная «Микоян» Традиционная', 'Колбаса ливерная традиционная', 113, '«Раменский деликатес»', 400)
ON CONFLICT (id) DO NOTHING;

INSERT INTO enum_definition (id, classifier_node_id, description) VALUES
    (1, 2, 'Структура'),
    (2, 13, 'Порционирование'),
    (3, 1, 'Оболочка'),
    (4, 3, 'Температура копчения')
ON CONFLICT (classifier_node_id) DO NOTHING;

INSERT INTO enum_value (enum_definition_id, value_str, value_int, value_real, sort_order)
SELECT v.* FROM (VALUES
    (1, 'Гомогенная',    NULL::INTEGER, NULL::FLOAT, 1),
    (1, 'Со шпиком',  NULL, NULL, 2),
    (1, 'С кусочками',   NULL, NULL, 3),
    (2, 'Перекрут', NULL, NULL, 1),
    (2, 'Фиксированная длина',  NULL, NULL, 2),
    (3, 'Натуральная',    NULL, NULL, 1),
    (3, 'Биополимерная', NULL, NULL, 2),
    (3, 'Герметичная',   NULL, NULL, 3),
    (3, 'Текстильная',   NULL, NULL, 4),
    (3, 'Целлофан',   NULL, NULL, 5),
    (3, 'Белок',   NULL, NULL, 6),
    (4, 'Холодное',     25, NULL, 1),
    (4, 'Тёплое', 50, NULL, 2),
    (4, 'Горячее', 120, NULL, 3)
) v(enum_definition_id, value_str, value_int, value_real, sort_order)
WHERE NOT EXISTS (
    SELECT 1 FROM enum_value ev
    WHERE ev.enum_definition_id = v.enum_definition_id AND ev.value_str = v.value_str
);

INSERT INTO product_attribute_value (product_id, enum_value_id)
SELECT v.product_id, ev.id
FROM (VALUES
    (1, 1, 'Гомогенная'),
    (1, 3, 'Целлофан'),
    (3, 1, 'Со шпиком'),
    (3, 3, 'Целлофан')
) v(product_id, enum_definition_id, value_str)
JOIN enum_value ev ON ev.enum_definition_id = v.enum_definition_id AND ev.value_str = v.value_str
WHERE NOT EXISTS (
    SELECT 1 FROM product_attribute_value pav
    WHERE pav.product_id = v.product_id AND pav.enum_value_id = ev.id
);

INSERT INTO unit_dimension (name) VALUES
    ('Масса'), ('Длина'), ('Температура'), ('Время'), ('Концентрация'), ('Безразмерная')
ON CONFLICT DO NOTHING;

INSERT INTO unit (dimension_id, name, symbol, to_base_factor, to_base_offset) VALUES
    (1, 'грамм',             'г',   1,       0),
    (1, 'килограмм',         'кг',  1000,    0),
    (2, 'миллиметр',         'мм',  1,       0),
    (2, 'сантиметр',         'см',  10,      0),
    (2, 'дюйм',              'in',  25.4,    0),
    (3, 'градус Цельсия',    '°C',  1,       273.15),
    (3, 'Кельвин',           'K',   1,       0),
    (4, 'минута',            'мин', 1,       0),
    (4, 'час',               'ч',   60,      0),
    (4, 'сутки',             'сут', 1440,    0),
    (5, 'процент',           '%',   1,       0),
    (6, 'штука',             'шт',  1,       0)
ON CONFLICT DO NOTHING;

-- параметры для узла «Варёное изделие» (2)
INSERT INTO parameter_definition (classifier_node_id, name, unit_id, value_type, sort_order)
SELECT 2, 'Температура варки', id, 'real', 1 FROM unit WHERE symbol='°C'
ON CONFLICT DO NOTHING;

INSERT INTO parameter_definition (classifier_node_id, name, unit_id, value_type, sort_order)
SELECT 2, 'Время варки', id, 'int', 2 FROM unit WHERE symbol='мин'
ON CONFLICT DO NOTHING;

INSERT INTO parameter_definition (classifier_node_id, name, unit_id, value_type, sort_order)
SELECT 2, 'Диаметр батона', id, 'real', 3 FROM unit WHERE symbol='мм'
ON CONFLICT DO NOTHING;

INSERT INTO parameter_definition (classifier_node_id, name, unit_id, value_type, sort_order)
SELECT 2, 'Содержание соли', id, 'real', 4 FROM unit WHERE symbol='%'
ON CONFLICT DO NOTHING;

-- параметры для узла «Копчёное изделие» (3)
INSERT INTO parameter_definition (classifier_node_id, name, unit_id, value_type, sort_order)
SELECT 3, 'Длительность копчения', id, 'real', 1 FROM unit WHERE symbol='ч'
ON CONFLICT DO NOTHING;

INSERT INTO parameter_definition (classifier_node_id, name, unit_id, value_type, sort_order)
SELECT 3, 'Выдержка после копчения', id, 'int', 2 FROM unit WHERE symbol='сут'
ON CONFLICT DO NOTHING;

INSERT INTO parameter_definition (classifier_node_id, name, unit_id, value_type, sort_order)
VALUES (3, 'Порода древесины', NULL, 'str', 3)  -- единица не используется
ON CONFLICT DO NOTHING;

-- параметры для узла «Цельномышечное» (4)
INSERT INTO parameter_definition (classifier_node_id, name, unit_id, value_type, sort_order)
SELECT 4, 'Выдержка посола', id, 'int', 1 FROM unit WHERE symbol='сут'
ON CONFLICT DO NOTHING;

INSERT INTO parameter_definition (classifier_node_id, name, unit_id, value_type, sort_order)
SELECT 4, 'Выход продукта', id, 'real', 2 FROM unit WHERE symbol='%'
ON CONFLICT DO NOTHING;

-- Пример добавления ограничения для параметра «Диаметр батона» (должен быть от 30 до 150 мм)
INSERT INTO parameter_numeric_constraint (parameter_definition_id, min_value, max_value)
SELECT id, 30, 150 FROM parameter_definition WHERE name = 'Диаметр батона' AND classifier_node_id = 2
ON CONFLICT (parameter_definition_id) DO NOTHING;

-- Остальные физические параметры не допускают отрицательных значений.
INSERT INTO parameter_numeric_constraint (parameter_definition_id, min_value, max_value)
SELECT pd.id, limits.min_value, limits.max_value
FROM (VALUES
    ('Температура варки', 0, 100),
    ('Время варки', 0, 1440),
    ('Содержание соли', 0, 100),
    ('Длительность копчения', 0, 72),
    ('Выдержка после копчения', 0, 365),
    ('Выдержка посола', 0, 365),
    ('Выход продукта', 0, 100)
) limits(name, min_value, max_value)
JOIN parameter_definition pd ON pd.name = limits.name
ON CONFLICT (parameter_definition_id) DO UPDATE
SET min_value = EXCLUDED.min_value,
    max_value = EXCLUDED.max_value;

-- =====================================================
-- 9. Несколько примеров значений параметров для проверки наследования и агрегатов
-- =====================================================

-- Для продукта 1 (узел 12 – потомок 2): добавим численное значение параметра «Содержание соли»
INSERT INTO product_parameter_value (product_id, parameter_definition_id, value_real)
SELECT 1, id, 2.5 FROM parameter_definition WHERE name = 'Содержание соли' AND classifier_node_id = 2
ON CONFLICT DO NOTHING;

-- Для продукта 2 (узел 12): значение «Диаметр батона»
INSERT INTO product_parameter_value (product_id, parameter_definition_id, value_int)
SELECT 2, id, 85 FROM parameter_definition WHERE name = 'Диаметр батона' AND classifier_node_id = 2
ON CONFLICT DO NOTHING;

-- Пример enum параметра: для узла 12 нет своего параметра, но наследуется? Наследуются только параметры, определённые на родителях.
-- Параметр «Температура копчения» определён на узле 3, не наследуется узлом 12 (т.к. 12 не потомок 3). Это нормально.

-- Обновим материализованное представление вручную после вставок
SELECT refresh_aggregates();

-- =====================================================
-- 10. Типы изделий
-- =====================================================

-- По отношению к производству: материал / комплектующее / продукция.
-- Продукция по структуре: деталь / сборочная единица / комплект / комплекс.
CREATE TABLE IF NOT EXISTS product_type (
    code             VARCHAR(16) PRIMARY KEY,
    name             TEXT        NOT NULL UNIQUE,
    production_role  VARCHAR(16) NOT NULL CHECK (production_role IN ('material', 'purchased', 'product')),
    can_have_bom     BOOLEAN     NOT NULL   -- материалы и комплектующие не имеют своего состава
);

INSERT INTO product_type (code, name, production_role, can_have_bom) VALUES
    ('material',  'Материал',                 'material',  FALSE),
    ('purchased', 'Комплектующее изделие',    'purchased', FALSE),
    ('part',      'Деталь',                   'product',   TRUE),
    ('assembly',  'Сборочная единица (узел)', 'product',   TRUE),
    ('kit',       'Комплект',                 'product',   TRUE),
    ('complex',   'Комплекс',                 'product',   TRUE)
ON CONFLICT (code) DO NOTHING;

-- =====================================================
-- 11. Изменения спецификации и новые поля изделия
-- =====================================================

CREATE TABLE IF NOT EXISTS bom_change (
    id           SERIAL    PRIMARY KEY,
    product_id   INTEGER   NOT NULL REFERENCES product(id) ON DELETE CASCADE,
    change_no    INTEGER   NOT NULL,   -- порядковый номер изменения у изделия
    description  TEXT      NOT NULL,
    author       TEXT      NOT NULL DEFAULT current_user,
    created_at   TIMESTAMP NOT NULL DEFAULT NOW(),
    UNIQUE (product_id, change_no)
);

-- Изделие: обозначение, тип, ЕИ количества, базовое изделие (для модификаций), последнее изменение.
-- Ограничения объявлены в самих колонках: если колонка уже есть, повторно они не создаются.
ALTER TABLE product
    ADD COLUMN IF NOT EXISTS designation       VARCHAR(64) UNIQUE,
    ADD COLUMN IF NOT EXISTS product_type_code VARCHAR(16) NOT NULL DEFAULT 'part' REFERENCES product_type(code),
    ADD COLUMN IF NOT EXISTS unit_id           INTEGER     REFERENCES unit(id),
    ADD COLUMN IF NOT EXISTS base_product_id   INTEGER     REFERENCES product(id) ON DELETE RESTRICT
                                                           CONSTRAINT chk_product_not_own_base CHECK (base_product_id <> id),
    ADD COLUMN IF NOT EXISTS last_change_id    INTEGER     CONSTRAINT fk_product_last_change
                                                           REFERENCES bom_change(id) ON DELETE SET NULL;

-- Базовая ЕИ класса: в ней сводятся нормы расхода по классу
ALTER TABLE classifier_node
    ADD COLUMN IF NOT EXISTS base_unit_id INTEGER REFERENCES unit(id);

-- =====================================================
-- 12. Материальная спецификация (BOM)
-- =====================================================

-- Норма расхода = quantity / per_quantity на единицу родителя.
-- is_base (флаг базы) бывает только у модификаций: норма берётся из базового изделия.
CREATE TABLE IF NOT EXISTS bom_item (
    id                 SERIAL        PRIMARY KEY,
    parent_product_id  INTEGER       NOT NULL REFERENCES product(id) ON DELETE CASCADE,
    component_id       INTEGER       NOT NULL REFERENCES product(id) ON DELETE RESTRICT,
    position_no        INTEGER       NOT NULL DEFAULT 0,
    quantity           NUMERIC(18,6) NOT NULL CHECK (quantity > 0),
    per_quantity       NUMERIC(18,6) NOT NULL DEFAULT 1 CHECK (per_quantity > 0),
    unit_id            INTEGER       NOT NULL REFERENCES unit(id),
    is_base            BOOLEAN       NOT NULL DEFAULT FALSE,

    UNIQUE (parent_product_id, component_id),
    CHECK (parent_product_id <> component_id)
);

CREATE INDEX IF NOT EXISTS ix_bom_item_component ON bom_item (component_id);

-- Журнал правок состава, заполняется триггером
CREATE TABLE IF NOT EXISTS bom_change_log (
    id                 BIGSERIAL     PRIMARY KEY,
    change_id          INTEGER       REFERENCES bom_change(id) ON DELETE SET NULL,
    parent_product_id  INTEGER       NOT NULL,   -- без FK, чтобы журнал переживал удаление позиции
    component_id       INTEGER       NOT NULL,
    operation          VARCHAR(8)    NOT NULL CHECK (operation IN ('add', 'update', 'remove')),
    old_quantity       NUMERIC(18,6),
    new_quantity       NUMERIC(18,6),
    old_per_quantity   NUMERIC(18,6),
    new_per_quantity   NUMERIC(18,6),
    old_unit_id        INTEGER,
    new_unit_id        INTEGER,
    old_is_base        BOOLEAN,
    new_is_base        BOOLEAN,
    changed_by         TEXT          NOT NULL DEFAULT current_user,
    changed_at         TIMESTAMP     NOT NULL DEFAULT NOW()
);

CREATE INDEX IF NOT EXISTS ix_bom_change_log_parent ON bom_change_log (parent_product_id, changed_at);

-- =====================================================
-- 13. Перевод единиц и действующий состав
-- =====================================================

-- Перевод значения между ЕИ одной размерности
CREATE OR REPLACE FUNCTION unit_convert(p_value NUMERIC, p_from_unit INTEGER, p_to_unit INTEGER)
RETURNS NUMERIC AS $$
DECLARE
    v_from unit%ROWTYPE;
    v_to   unit%ROWTYPE;
BEGIN
    IF p_value IS NULL OR p_from_unit IS NULL OR p_to_unit IS NULL OR p_from_unit = p_to_unit THEN
        RETURN p_value;
    END IF;

    SELECT * INTO v_from FROM unit WHERE id = p_from_unit;
    SELECT * INTO v_to   FROM unit WHERE id = p_to_unit;

    IF v_from.dimension_id IS DISTINCT FROM v_to.dimension_id THEN
        RAISE EXCEPTION 'Нельзя перевести «%» в «%»: разные размерности', v_from.symbol, v_to.symbol;
    END IF;

    RETURN (p_value * v_from.to_base_factor + v_from.to_base_offset - v_to.to_base_offset) / v_to.to_base_factor;
END;
$$ LANGUAGE plpgsql STABLE;

-- Состав первого уровня с учётом модификаций: свои позиции + позиции с флагом базы,
-- нормы которых берутся из базового изделия (рекурсивно по цепочке баз)
CREATE OR REPLACE FUNCTION bom_effective(p_product_id INTEGER)
RETURNS TABLE (
    bom_item_id   INTEGER,
    component_id  INTEGER,
    position_no   INTEGER,
    quantity      NUMERIC,
    per_quantity  NUMERIC,
    unit_id       INTEGER,
    is_base       BOOLEAN
) AS $$
#variable_conflict use_column
DECLARE
    v_base INTEGER;
BEGIN
    SELECT p.base_product_id INTO v_base FROM product p WHERE p.id = p_product_id;

    RETURN QUERY
    SELECT b.id, b.component_id, b.position_no, b.quantity::NUMERIC, b.per_quantity::NUMERIC, b.unit_id, FALSE
    FROM bom_item b
    WHERE b.parent_product_id = p_product_id AND NOT b.is_base;

    IF v_base IS NOT NULL THEN
        RETURN QUERY
        SELECT own.id, base.component_id, own.position_no, base.quantity, base.per_quantity, base.unit_id, TRUE
        FROM bom_item own
        JOIN bom_effective(v_base) base ON base.component_id = own.component_id
        WHERE own.parent_product_id = p_product_id AND own.is_base;
    END IF;
END;
$$ LANGUAGE plpgsql STABLE;

-- =====================================================
-- 14. Триггеры спецификации
-- =====================================================

-- Проверка позиции: тип родителя, размерность ЕИ, флаг базы, отсутствие циклов
CREATE OR REPLACE FUNCTION check_bom_item()
RETURNS TRIGGER AS $$
DECLARE
    v_parent_type     product_type%ROWTYPE;
    v_base            INTEGER;
    v_component_unit  INTEGER;
BEGIN
    SELECT pt.* INTO v_parent_type
    FROM product p
    JOIN product_type pt ON pt.code = p.product_type_code
    WHERE p.id = NEW.parent_product_id;

    IF NOT v_parent_type.can_have_bom THEN
        RAISE EXCEPTION 'Изделие типа «%» не может иметь состав', v_parent_type.name;
    END IF;

    SELECT unit_id INTO v_component_unit FROM product WHERE id = NEW.component_id;

    IF v_component_unit IS NOT NULL AND NOT EXISTS (
        SELECT 1
        FROM unit a
        JOIN unit b ON a.dimension_id = b.dimension_id
        WHERE a.id = NEW.unit_id AND b.id = v_component_unit
    ) THEN
        RAISE EXCEPTION 'ЕИ нормы (unit_id=%) не совпадает по размерности с ЕИ компонента (unit_id=%)',
                        NEW.unit_id, v_component_unit;
    END IF;

    -- Отредактированная унаследованная позиция становится собственной
    IF TG_OP = 'UPDATE' AND OLD.is_base AND NEW.is_base
       AND (NEW.quantity, NEW.per_quantity, NEW.unit_id) IS DISTINCT FROM (OLD.quantity, OLD.per_quantity, OLD.unit_id) THEN
        NEW.is_base := FALSE;
    END IF;

    IF NEW.is_base THEN
        SELECT base_product_id INTO v_base FROM product WHERE id = NEW.parent_product_id;

        IF v_base IS NULL THEN
            RAISE EXCEPTION 'Флаг базы допустим только у модификаций (изделие % не имеет базового)', NEW.parent_product_id;
        END IF;

        IF NOT EXISTS (SELECT 1 FROM bom_effective(v_base) e WHERE e.component_id = NEW.component_id) THEN
            RAISE EXCEPTION 'Компонент % отсутствует в спецификации базового изделия %', NEW.component_id, v_base;
        END IF;
    END IF;

    -- Родитель не должен входить в состав компонента на любой глубине
    IF EXISTS (
        WITH RECURSIVE sub AS (
            SELECT NEW.component_id AS id

            UNION

            SELECT b.component_id
            FROM bom_item b
            JOIN sub ON b.parent_product_id = sub.id
        )
        SELECT 1 FROM sub WHERE id = NEW.parent_product_id
    ) THEN
        RAISE EXCEPTION 'Изделие % уже входит в состав компонента % — получится цикл',
                        NEW.parent_product_id, NEW.component_id;
    END IF;

    RETURN NEW;
END;
$$ LANGUAGE plpgsql;

CREATE OR REPLACE TRIGGER trg_check_bom_item
BEFORE INSERT OR UPDATE ON bom_item
FOR EACH ROW
EXECUTE FUNCTION check_bom_item();

-- Проверка изделия: тип без состава и замкнутая цепочка базовых изделий
CREATE OR REPLACE FUNCTION check_product_bom_rules()
RETURNS TRIGGER AS $$
BEGIN
    IF NOT (SELECT can_have_bom FROM product_type WHERE code = NEW.product_type_code)
       AND EXISTS (SELECT 1 FROM bom_item WHERE parent_product_id = NEW.id) THEN
        RAISE EXCEPTION 'Изделие % имеет состав, тип «%» недопустим', NEW.id, NEW.product_type_code;
    END IF;

    IF NEW.base_product_id IS NOT NULL AND EXISTS (
        WITH RECURSIVE chain AS (
            SELECT NEW.base_product_id AS id

            UNION

            SELECT p.base_product_id
            FROM product p
            JOIN chain c ON p.id = c.id
            WHERE p.base_product_id IS NOT NULL
        )
        SELECT 1 FROM chain WHERE id = NEW.id
    ) THEN
        RAISE EXCEPTION 'Изделие % не может быть модификацией своей же модификации', NEW.id;
    END IF;

    RETURN NEW;
END;
$$ LANGUAGE plpgsql;

CREATE OR REPLACE TRIGGER trg_check_product_bom_rules
BEFORE INSERT OR UPDATE OF product_type_code, base_product_id ON product
FOR EACH ROW
EXECUTE FUNCTION check_product_bom_rules();

-- Позицию убрали из базового изделия — убираем её унаследованные копии у модификаций
CREATE OR REPLACE FUNCTION propagate_bom_delete_to_modifications()
RETURNS TRIGGER AS $$
BEGIN
    DELETE FROM bom_item b
    USING product m
    WHERE m.base_product_id = OLD.parent_product_id
      AND b.parent_product_id = m.id
      AND b.component_id = OLD.component_id
      AND b.is_base;

    RETURN NULL;
END;
$$ LANGUAGE plpgsql;

CREATE OR REPLACE TRIGGER trg_propagate_bom_delete
AFTER DELETE ON bom_item
FOR EACH ROW
EXECUTE FUNCTION propagate_bom_delete_to_modifications();

-- Позицию добавили в базовое изделие — заводим её унаследованную копию у модификаций,
-- чтобы состав модификаций не отставал от базы
CREATE OR REPLACE FUNCTION propagate_bom_insert_to_modifications()
RETURNS TRIGGER AS $$
BEGIN
    INSERT INTO bom_item (parent_product_id, component_id, position_no, quantity, per_quantity, unit_id, is_base)
    SELECT m.id, NEW.component_id, NEW.position_no, NEW.quantity, NEW.per_quantity, NEW.unit_id, TRUE
    FROM product m
    WHERE m.base_product_id = NEW.parent_product_id
    ON CONFLICT (parent_product_id, component_id) DO NOTHING;

    RETURN NULL;
END;
$$ LANGUAGE plpgsql;

CREATE OR REPLACE TRIGGER trg_propagate_bom_insert
AFTER INSERT ON bom_item
FOR EACH ROW
EXECUTE FUNCTION propagate_bom_insert_to_modifications();

-- Журналирование правок; изменение берётся из bom.change_id (его ставит register_change),
-- автор — из bom_change.author, если изменение известно, иначе текущий пользователь БД
CREATE OR REPLACE FUNCTION log_bom_change()
RETURNS TRIGGER AS $$
DECLARE
    v_row        bom_item%ROWTYPE;
    v_change_id  INTEGER;
    v_author     TEXT;
BEGIN
    IF TG_OP = 'DELETE' THEN
        v_row := OLD;
    ELSE
        v_row := NEW;
    END IF;

    -- Изделие удалено целиком: его история удаляется каскадом
    IF NOT EXISTS (SELECT 1 FROM product WHERE id = v_row.parent_product_id) THEN
        RETURN NULL;
    END IF;

    SELECT id, author INTO v_change_id, v_author
    FROM bom_change
    WHERE id = NULLIF(current_setting('bom.change_id', TRUE), '')::INTEGER
      AND product_id = v_row.parent_product_id;

    v_author := COALESCE(v_author, current_user);

    IF TG_OP = 'INSERT' THEN
        INSERT INTO bom_change_log (change_id, parent_product_id, component_id, operation,
                                    new_quantity, new_per_quantity, new_unit_id, new_is_base, changed_by)
        VALUES (v_change_id, NEW.parent_product_id, NEW.component_id, 'add',
                NEW.quantity, NEW.per_quantity, NEW.unit_id, NEW.is_base, v_author);
    ELSIF TG_OP = 'UPDATE' THEN
        INSERT INTO bom_change_log (change_id, parent_product_id, component_id, operation,
                                    old_quantity, new_quantity, old_per_quantity, new_per_quantity,
                                    old_unit_id, new_unit_id, old_is_base, new_is_base, changed_by)
        VALUES (v_change_id, NEW.parent_product_id, NEW.component_id, 'update',
                OLD.quantity, NEW.quantity, OLD.per_quantity, NEW.per_quantity,
                OLD.unit_id, NEW.unit_id, OLD.is_base, NEW.is_base, v_author);
    ELSE
        INSERT INTO bom_change_log (change_id, parent_product_id, component_id, operation,
                                    old_quantity, old_per_quantity, old_unit_id, old_is_base, changed_by)
        VALUES (v_change_id, OLD.parent_product_id, OLD.component_id, 'remove',
                OLD.quantity, OLD.per_quantity, OLD.unit_id, OLD.is_base, v_author);
    END IF;

    RETURN NULL;
END;
$$ LANGUAGE plpgsql;

CREATE OR REPLACE TRIGGER trg_log_bom_change
AFTER INSERT OR UPDATE OR DELETE ON bom_item
FOR EACH ROW
EXECUTE FUNCTION log_bom_change();

-- =====================================================
-- 15. Процедуры бизнес-логики
-- =====================================================

-- REGISTER_CHANGE: регистрирует изменение и делает его текущим для транзакции,
-- последующие правки состава этого изделия попадут в журнал с этим изменением.
-- Прежняя версия с двумя аргументами заменяется: перегрузку убираем, вызовы с 2 аргументами
-- продолжают работать через значение по умолчанию p_author.
CREATE OR REPLACE FUNCTION register_change(p_id_prod INTEGER, p_change_desc TEXT, p_author TEXT DEFAULT NULL)
RETURNS INTEGER AS $$
DECLARE
    v_id     INTEGER;
    v_author TEXT;
BEGIN
    IF NOT EXISTS (SELECT 1 FROM product WHERE id = p_id_prod) THEN
        RAISE EXCEPTION 'Нет изделия %', p_id_prod;
    END IF;

    IF COALESCE(TRIM(p_change_desc), '') = '' THEN
        RAISE EXCEPTION 'Нужно описание изменения';
    END IF;

    v_author := COALESCE(NULLIF(TRIM(p_author), ''), current_user);

    INSERT INTO bom_change (product_id, change_no, description, author)
    VALUES (
        p_id_prod,
        (SELECT COALESCE(MAX(change_no), 0) + 1 FROM bom_change WHERE product_id = p_id_prod),
        p_change_desc,
        v_author
    )
    RETURNING id INTO v_id;

    UPDATE product SET last_change_id = v_id WHERE id = p_id_prod;
    -- TRUE: настройка живёт до конца транзакции и не утекает в следующий запрос
    PERFORM set_config('bom.change_id', v_id::TEXT, TRUE);

    RETURN v_id;
END;
$$ LANGUAGE plpgsql;

-- CREATE_MODIFICATION: новое изделие на основе базового,
-- базовая спецификация копируется с флагом базы
CREATE OR REPLACE FUNCTION create_modification(p_id_base INTEGER, p_name VARCHAR, p_designation VARCHAR DEFAULT NULL)
RETURNS INTEGER AS $$
DECLARE
    v_base  product%ROWTYPE;
    v_id    INTEGER;
BEGIN
    SELECT * INTO v_base FROM product WHERE id = p_id_base;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'Нет базового изделия %', p_id_base;
    END IF;

    INSERT INTO product (classifier_node_id, sku, name, price, supplier, weight_gram,
                         designation, product_type_code, unit_id, base_product_id)
    VALUES (v_base.classifier_node_id, NULL, p_name, v_base.price, v_base.supplier, v_base.weight_gram,
            p_designation, v_base.product_type_code, v_base.unit_id, p_id_base)
    RETURNING id INTO v_id;

    PERFORM register_change(v_id, format('Создана модификация изделия %s «%s»', p_id_base, v_base.name));

    INSERT INTO bom_item (parent_product_id, component_id, position_no, quantity, per_quantity, unit_id, is_base)
    SELECT v_id, e.component_id, e.position_no, e.quantity, e.per_quantity, e.unit_id, TRUE
    FROM bom_effective(p_id_base) e;

    -- Характеристики (перечисления) базового изделия наследуются модификацией
    INSERT INTO product_attribute_value (product_id, enum_value_id)
    SELECT v_id, pav.enum_value_id
    FROM product_attribute_value pav
    WHERE pav.product_id = p_id_base;

    -- Значения параметров базового изделия тоже копируются как начальные
    INSERT INTO product_parameter_value (product_id, parameter_definition_id,
                                         value_str, value_int, value_real, value_enum_id)
    SELECT v_id, ppv.parameter_definition_id,
           ppv.value_str, ppv.value_int, ppv.value_real, ppv.value_enum_id
    FROM product_parameter_value ppv
    WHERE ppv.product_id = p_id_base;

    RETURN v_id;
END;
$$ LANGUAGE plpgsql;

-- FIND_BOM: дерево состава на всю глубину.
-- norm — норма на единицу родителя, total_quantity — расход на 1 изделие верхнего уровня в ЕИ компонента
CREATE OR REPLACE FUNCTION find_bom(p_id_prod INTEGER)
RETURNS TABLE (
    lvl                INTEGER,
    parent_product_id  INTEGER,
    component_id       INTEGER,
    designation        VARCHAR,
    name               TEXT,
    product_type_code  VARCHAR,
    classifier_node_id INTEGER,
    norm               NUMERIC,
    norm_unit          VARCHAR,
    total_quantity     NUMERIC,
    total_unit_id      INTEGER,
    total_unit         VARCHAR,
    is_base            BOOLEAN,
    path               INTEGER[]
) AS $$
    WITH RECURSIVE tree AS (
        -- Базовый случай: состав самого изделия
        SELECT
            1 AS lvl,
            p_id_prod AS parent_product_id,
            e.component_id,
            e.quantity / e.per_quantity AS norm,
            e.unit_id AS norm_unit_id,
            unit_convert(e.quantity / e.per_quantity, e.unit_id, COALESCE(c.unit_id, e.unit_id)) AS total_quantity,
            COALESCE(c.unit_id, e.unit_id) AS total_unit_id,
            e.is_base,
            ARRAY[p_id_prod, e.component_id] AS path,
            ARRAY[e.position_no, e.component_id] AS sort_key
        FROM bom_effective(p_id_prod) e
        JOIN product c ON c.id = e.component_id

        UNION ALL

        -- Спускаемся в состав компонентов
        SELECT
            t.lvl + 1,
            t.component_id,
            e.component_id,
            e.quantity / e.per_quantity,
            e.unit_id,
            t.total_quantity * unit_convert(e.quantity / e.per_quantity, e.unit_id, COALESCE(c.unit_id, e.unit_id)),
            COALESCE(c.unit_id, e.unit_id),
            e.is_base,
            t.path || e.component_id,
            t.sort_key || ARRAY[e.position_no, e.component_id]
        FROM tree t
        CROSS JOIN LATERAL bom_effective(t.component_id) e
        JOIN product c ON c.id = e.component_id
        WHERE e.component_id <> ALL (t.path)
    )
    SELECT
        t.lvl,
        t.parent_product_id,
        t.component_id,
        c.designation,
        c.name,
        c.product_type_code,
        c.classifier_node_id,
        trim_scale(t.norm),
        nu.symbol,
        trim_scale(t.total_quantity),
        t.total_unit_id,
        tu.symbol,
        t.is_base,
        t.path
    FROM tree t
    JOIN product c  ON c.id  = t.component_id
    JOIN unit    nu ON nu.id = t.norm_unit_id
    JOIN unit    tu ON tu.id = t.total_unit_id
    ORDER BY t.sort_key;
$$ LANGUAGE sql STABLE;

-- CALC_BOM: сводные нормы расхода на p_q изделий.
-- p_id_class = NULL — все ресурсы нижнего уровня, иначе — компоненты класса и его подклассов
CREATE OR REPLACE FUNCTION calc_bom(p_id_prod INTEGER, p_q DOUBLE PRECISION DEFAULT 1, p_id_class INTEGER DEFAULT NULL)
RETURNS TABLE (
    component_id       INTEGER,
    designation        VARCHAR,
    name               TEXT,
    classifier_node_id INTEGER,
    class_name         TEXT,
    product_type_code  VARCHAR,
    total_quantity     NUMERIC,
    unit               VARCHAR,
    total_cost         NUMERIC
) AS $$
    WITH RECURSIVE class_tree AS (
        SELECT id FROM classifier_node WHERE id = p_id_class

        UNION ALL

        SELECT cn.id
        FROM classifier_node cn
        JOIN class_tree ct ON cn.parent_id = ct.id
    )
    SELECT
        f.component_id,
        f.designation,
        f.name,
        f.classifier_node_id,
        cn.name,
        f.product_type_code,
        trim_scale(SUM(f.total_quantity) * p_q::NUMERIC),
        f.total_unit,
        ROUND(SUM(f.total_quantity) * p_q::NUMERIC * c.price, 2)   -- цена за ЕИ количества изделия
    FROM find_bom(p_id_prod) f
    JOIN product c          ON c.id  = f.component_id
    JOIN classifier_node cn ON cn.id = f.classifier_node_id
    WHERE CASE
        WHEN p_id_class IS NULL THEN NOT EXISTS (SELECT 1 FROM bom_effective(f.component_id))
        ELSE f.classifier_node_id IN (SELECT id FROM class_tree)
    END
    GROUP BY f.component_id, f.designation, f.name, f.classifier_node_id, cn.name,
             f.product_type_code, f.total_unit, c.price
    ORDER BY cn.name, f.name;
$$ LANGUAGE sql STABLE;

-- Сводные нормы по классам ресурсов; количество приводится к базовой ЕИ класса, если она подходит
CREATE OR REPLACE FUNCTION calc_bom_by_class(p_id_prod INTEGER, p_q DOUBLE PRECISION DEFAULT 1)
RETURNS TABLE (
    classifier_node_id INTEGER,
    class_name         TEXT,
    total_quantity     NUMERIC,
    unit               VARCHAR,
    total_cost         NUMERIC
) AS $$
    SELECT
        r.classifier_node_id,
        r.class_name,
        trim_scale(SUM(unit_convert(r.total_quantity, u.id, COALESCE(bu.id, u.id)))),
        COALESCE(bu.symbol, u.symbol),
        SUM(r.total_cost)
    FROM calc_bom(p_id_prod, p_q) r
    JOIN unit u             ON u.symbol = r.unit
    JOIN classifier_node cn ON cn.id = r.classifier_node_id
    LEFT JOIN unit bu       ON bu.id = cn.base_unit_id AND bu.dimension_id = u.dimension_id
    GROUP BY r.classifier_node_id, r.class_name, COALESCE(bu.symbol, u.symbol)
    ORDER BY r.class_name;
$$ LANGUAGE sql STABLE;

-- =====================================================
-- 16. Пример спецификации: фарш, колбаса, набор, модификация
-- =====================================================

INSERT INTO unit (dimension_id, name, symbol, to_base_factor, to_base_offset) VALUES
    (1, 'тонна', 'т', 1000000, 0),
    (2, 'метр',  'м', 1000,    0)
ON CONFLICT DO NOTHING;

INSERT INTO classifier_node (id, parent_id, name, unit, sort_order) VALUES
(21, NULL, 'Сырьё и материалы',  'кг', 10),
(22, 21, 'Мясное сырьё',  'кг', 1),
(23, 21, 'Специи и добавки',  'кг', 2),
(24, 21, 'Оболочка и упаковка',  NULL, 3),
(25, NULL, 'Полуфабрикаты',  'кг', 11),
(26, NULL, 'Наборы',  'шт', 12)
ON CONFLICT DO NOTHING;

UPDATE classifier_node SET base_unit_id = (SELECT id FROM unit WHERE symbol = 'кг')
WHERE id IN (21, 22, 23, 25) AND base_unit_id IS NULL;

INSERT INTO product (id, classifier_node_id, sku, name, price, supplier, weight_gram, designation, product_type_code, unit_id) VALUES
(7, 22, NULL, 'Говядина жилованная высшего сорта', 650, 'ООО «Мираторг»', 1000, 'СР-01.001', 'material', (SELECT id FROM unit WHERE symbol = 'кг')),
(8, 22, NULL, 'Свинина жилованная полужирная', 420, 'ООО «Мираторг»', 1000, 'СР-01.002', 'material', (SELECT id FROM unit WHERE symbol = 'кг')),
(9, 23, NULL, 'Молоко сухое обезжиренное', 310, 'АО «Молочный союз»', 1000, 'СР-02.001', 'material', (SELECT id FROM unit WHERE symbol = 'кг')),
(10, 23, NULL, 'Соль нитритная', 60, 'ООО «Галит»', 1000, 'СР-02.002', 'material', (SELECT id FROM unit WHERE symbol = 'кг')),
(11, 23, NULL, 'Мускатный орех молотый', 2400, 'ООО «Пряности»', 1000, 'СР-02.003', 'material', (SELECT id FROM unit WHERE symbol = 'кг')),
(12, 24, NULL, 'Оболочка полиамидная Ø60', 35, 'ООО «Атлантис-Пак»', 20, 'УП-01.001', 'purchased', (SELECT id FROM unit WHERE symbol = 'м')),
(13, 24, NULL, 'Клипса алюминиевая', 1, 'ООО «Поли-клип»', 1, 'УП-01.002', 'purchased', (SELECT id FROM unit WHERE symbol = 'шт')),
(14, 25, NULL, 'Фарш «Докторский»', 0, 'Собственное производство', 1000, 'ПФ-01.001', 'part', (SELECT id FROM unit WHERE symbol = 'кг')),
(15, 26, NULL, 'Набор «Мясная классика»', 1100, 'Собственное производство', 1150, 'НБ-01.001', 'kit', (SELECT id FROM unit WHERE symbol = 'шт'))
ON CONFLICT DO NOTHING;

SELECT sync_id_sequences();

-- Готовые колбасы учитываются в штуках, докторская — сборочная единица (фарш + оболочка + клипсы)
UPDATE product SET unit_id = (SELECT id FROM unit WHERE symbol = 'шт') WHERE id BETWEEN 1 AND 6 AND unit_id IS NULL;
UPDATE product SET product_type_code = 'assembly', designation = 'КЛ-01.001' WHERE id = 1 AND designation IS NULL;

DO $$
DECLARE
    v_mod INTEGER;
BEGIN
    -- Пример уже загружен
    IF EXISTS (SELECT 1 FROM bom_item WHERE parent_product_id IN (1, 14, 15)) THEN
        RETURN;
    END IF;

    -- Рецептура фарша на 100 кг
    PERFORM register_change(14, 'Утверждена рецептура фарша «Докторский»');
    INSERT INTO bom_item (parent_product_id, component_id, position_no, quantity, per_quantity, unit_id) VALUES
        (14, 7,  1, 25,   100, (SELECT id FROM unit WHERE symbol = 'кг')),
        (14, 8,  2, 70,   100, (SELECT id FROM unit WHERE symbol = 'кг')),
        (14, 9,  3, 2,    100, (SELECT id FROM unit WHERE symbol = 'кг')),
        (14, 10, 4, 2100, 100, (SELECT id FROM unit WHERE symbol = 'г')),
        (14, 11, 5, 50,   100, (SELECT id FROM unit WHERE symbol = 'г'));

    -- Батон 400 г: фарш с учётом потерь, оболочка, 2 клипсы
    PERFORM register_change(1, 'Утверждена спецификация батона 400 г');
    INSERT INTO bom_item (parent_product_id, component_id, position_no, quantity, per_quantity, unit_id) VALUES
        (1, 14, 1, 440, 1, (SELECT id FROM unit WHERE symbol = 'г')),
        (1, 12, 2, 32,  1, (SELECT id FROM unit WHERE symbol = 'см')),
        (1, 13, 3, 2,   1, (SELECT id FROM unit WHERE symbol = 'шт'));

    PERFORM register_change(15, 'Утверждён состав набора');
    INSERT INTO bom_item (parent_product_id, component_id, position_no, quantity, per_quantity, unit_id) VALUES
        (15, 1, 1, 2, 1, (SELECT id FROM unit WHERE symbol = 'шт')),
        (15, 4, 2, 1, 1, (SELECT id FROM unit WHERE symbol = 'шт'));

    -- Модификация: батон 800 г, фарш и оболочка свои, клипсы наследуются из базы
    v_mod := create_modification(1, 'Колбаса докторская Клинская 800 г', 'КЛ-01.001-01');
    PERFORM register_change(v_mod, 'Батон 800 г: увеличены нормы фарша и оболочки');
    UPDATE bom_item SET quantity = 880 WHERE parent_product_id = v_mod AND component_id = 14;
    UPDATE bom_item SET quantity = 55  WHERE parent_product_id = v_mod AND component_id = 12;
    UPDATE product SET weight_gram = 800, price = 960 WHERE id = v_mod;

    PERFORM set_config('bom.change_id', '', TRUE);
END;
$$;

-- =====================================================
-- 17. Дополнительные реалистичные данные по колбасным изделиям
-- =====================================================

-- Эти параметры определены на корневой категории 1 и поэтому
-- наследуются только товарами из ветки «Колбасное изделие».
INSERT INTO parameter_definition (classifier_node_id, name, unit_id, value_type, sort_order)
SELECT 1, v.name, u.id, v.value_type, v.sort_order
FROM (VALUES
    ('Массовая доля белка', 'real', 5),
    ('Массовая доля жира', 'real', 6),
    ('Срок годности', 'int', 7),
    ('Температура хранения', 'real', 8)
) v(name, value_type, sort_order)
JOIN unit u ON u.symbol = CASE
    WHEN v.name IN ('Массовая доля белка', 'Массовая доля жира') THEN '%'
    WHEN v.name = 'Срок годности' THEN 'сут'
    ELSE '°C'
END
ON CONFLICT (classifier_node_id, name) DO UPDATE
SET unit_id = EXCLUDED.unit_id,
    value_type = EXCLUDED.value_type,
    sort_order = EXCLUDED.sort_order;

INSERT INTO parameter_numeric_constraint (parameter_definition_id, min_value, max_value)
SELECT pd.id, v.min_value, v.max_value
FROM (VALUES
    ('Массовая доля белка', 5, 25),
    ('Массовая доля жира', 5, 50),
    ('Срок годности', 1, 60),
    ('Температура хранения', -5, 8)
) v(name, min_value, max_value)
JOIN parameter_definition pd
  ON pd.classifier_node_id = 1 AND pd.name = v.name
ON CONFLICT (parameter_definition_id) DO UPDATE
SET min_value = EXCLUDED.min_value,
    max_value = EXCLUDED.max_value;

-- Температура и время варки, диаметр батона и содержание соли
-- заданы для всех товаров этой ветки, включая модификацию 800 г.
INSERT INTO product_parameter_value (
    product_id, parameter_definition_id, value_int, value_real
)
SELECT p.id, pd.id, v.value_int, v.value_real
FROM (VALUES
    (1, 'Температура варки', NULL::INTEGER, 72.0::NUMERIC),
    (1, 'Время варки', 90, NULL::NUMERIC),
    (1, 'Диаметр батона', NULL::INTEGER, 65.0::NUMERIC),
    (1, 'Содержание соли', NULL::INTEGER, 2.5::NUMERIC),
    (2, 'Температура варки', NULL::INTEGER, 72.0::NUMERIC),
    (2, 'Время варки', 90, NULL::NUMERIC),
    (2, 'Диаметр батона', NULL::INTEGER, 85.0::NUMERIC),
    (2, 'Содержание соли', NULL::INTEGER, 2.3::NUMERIC),
    (3, 'Температура варки', NULL::INTEGER, 72.0::NUMERIC),
    (3, 'Время варки', 80, NULL::NUMERIC),
    (3, 'Диаметр батона', NULL::INTEGER, 65.0::NUMERIC),
    (3, 'Содержание соли', NULL::INTEGER, 2.5::NUMERIC),
    (4, 'Температура варки', NULL::INTEGER, 75.0::NUMERIC),
    (4, 'Время варки', 60, NULL::NUMERIC),
    (4, 'Диаметр батона', NULL::INTEGER, 60.0::NUMERIC),
    (4, 'Содержание соли', NULL::INTEGER, 2.2::NUMERIC),
    (5, 'Температура варки', NULL::INTEGER, 75.0::NUMERIC),
    (5, 'Время варки', 60, NULL::NUMERIC),
    (5, 'Диаметр батона', NULL::INTEGER, 60.0::NUMERIC),
    (5, 'Содержание соли', NULL::INTEGER, 2.4::NUMERIC),
    (6, 'Температура варки', NULL::INTEGER, 75.0::NUMERIC),
    (6, 'Время варки', 65, NULL::NUMERIC),
    (6, 'Диаметр батона', NULL::INTEGER, 60.0::NUMERIC),
    (6, 'Содержание соли', NULL::INTEGER, 2.4::NUMERIC),
    (16, 'Температура варки', NULL::INTEGER, 72.0::NUMERIC),
    (16, 'Время варки', 105, NULL::NUMERIC),
    (16, 'Диаметр батона', NULL::INTEGER, 65.0::NUMERIC),
    (16, 'Содержание соли', NULL::INTEGER, 2.5::NUMERIC)
) v(product_id, name, value_int, value_real)
JOIN product p ON p.id = v.product_id
JOIN parameter_definition pd
  ON pd.classifier_node_id = 2 AND pd.name = v.name
ON CONFLICT (product_id, parameter_definition_id) DO UPDATE
SET value_int = EXCLUDED.value_int,
    value_real = EXCLUDED.value_real,
    value_str = NULL,
    value_enum_id = NULL;

-- Общие для ветки характеристики состава, срока хранения и хранения.
INSERT INTO product_parameter_value (
    product_id, parameter_definition_id, value_int, value_real
)
SELECT p.id, pd.id, v.value_int, v.value_real
FROM (VALUES
    (1, 'Массовая доля белка', NULL::INTEGER, 12.5::NUMERIC),
    (1, 'Массовая доля жира', NULL::INTEGER, 22.0::NUMERIC),
    (1, 'Срок годности', 20, NULL::NUMERIC),
    (1, 'Температура хранения', NULL::INTEGER, 2.0::NUMERIC),
    (2, 'Массовая доля белка', NULL::INTEGER, 12.0::NUMERIC),
    (2, 'Массовая доля жира', NULL::INTEGER, 22.0::NUMERIC),
    (2, 'Срок годности', 30, NULL::NUMERIC),
    (2, 'Температура хранения', NULL::INTEGER, 2.0::NUMERIC),
    (3, 'Массовая доля белка', NULL::INTEGER, 11.0::NUMERIC),
    (3, 'Массовая доля жира', NULL::INTEGER, 28.0::NUMERIC),
    (3, 'Срок годности', 20, NULL::NUMERIC),
    (3, 'Температура хранения', NULL::INTEGER, 2.0::NUMERIC),
    (4, 'Массовая доля белка', NULL::INTEGER, 8.0::NUMERIC),
    (4, 'Массовая доля жира', NULL::INTEGER, 22.0::NUMERIC),
    (4, 'Срок годности', 7, NULL::NUMERIC),
    (4, 'Температура хранения', NULL::INTEGER, 2.0::NUMERIC),
    (5, 'Массовая доля белка', NULL::INTEGER, 8.5::NUMERIC),
    (5, 'Массовая доля жира', NULL::INTEGER, 25.0::NUMERIC),
    (5, 'Срок годности', 10, NULL::NUMERIC),
    (5, 'Температура хранения', NULL::INTEGER, 2.0::NUMERIC),
    (6, 'Массовая доля белка', NULL::INTEGER, 9.0::NUMERIC),
    (6, 'Массовая доля жира', NULL::INTEGER, 24.0::NUMERIC),
    (6, 'Срок годности', 10, NULL::NUMERIC),
    (6, 'Температура хранения', NULL::INTEGER, 2.0::NUMERIC),
    (16, 'Массовая доля белка', NULL::INTEGER, 12.5::NUMERIC),
    (16, 'Массовая доля жира', NULL::INTEGER, 22.0::NUMERIC),
    (16, 'Срок годности', 20, NULL::NUMERIC),
    (16, 'Температура хранения', NULL::INTEGER, 2.0::NUMERIC)
) v(product_id, name, value_int, value_real)
JOIN product p ON p.id = v.product_id
JOIN parameter_definition pd
  ON pd.classifier_node_id = 1 AND pd.name = v.name
ON CONFLICT (product_id, parameter_definition_id) DO UPDATE
SET value_int = EXCLUDED.value_int,
    value_real = EXCLUDED.value_real,
    value_str = NULL,
    value_enum_id = NULL;

-- Характеристики: структура продукта и тип оболочки.
INSERT INTO product_attribute_value (product_id, enum_value_id)
SELECT v.product_id, ev.id
FROM (VALUES
    (1, 1, 'Гомогенная'), (2, 1, 'Гомогенная'), (3, 1, 'Со шпиком'),
    (4, 1, 'С кусочками'), (5, 1, 'Гомогенная'), (6, 1, 'Гомогенная'),
    (1, 3, 'Целлофан'), (2, 3, 'Целлофан'), (3, 3, 'Целлофан'),
    (4, 3, 'Натуральная'), (5, 3, 'Белок'), (6, 3, 'Натуральная'),
    (16, 1, 'Гомогенная'), (16, 3, 'Целлофан')
) v(product_id, enum_definition_id, value_str)
JOIN enum_value ev
  ON ev.enum_definition_id = v.enum_definition_id
 AND ev.value_str = v.value_str
WHERE NOT EXISTS (
    SELECT 1
    FROM product_attribute_value pav
    WHERE pav.product_id = v.product_id
      AND pav.enum_value_id = ev.id
);

-- Обновим материализованное представление после вставок
SELECT refresh_aggregates();

-- =====================================================
-- 18. Расширенный каталог колбасных изделий
-- =====================================================

INSERT INTO product (
    id, classifier_node_id, sku, name, price, supplier, weight_gram,
    designation, product_type_code, unit_id
) VALUES
    (17, 12, 'Докторская ГОСТ категория А', 'Колбаса докторская ГОСТ', 520, 'ОАО «Мясокомбинат Клинский»', 500, 'КЛ-01.002', 'part', (SELECT id FROM unit WHERE symbol = 'шт')),
    (18, 12, 'Молочная варёная', 'Колбаса молочная', 390, 'ООО «Мясной стандарт»', 500, 'КЛ-01.003', 'part', (SELECT id FROM unit WHERE symbol = 'шт')),
    (19, 13, 'Сосиски сливочные', 'Сосиски сливочные', 360, 'ООО «Мясной стандарт»', 400, 'СО-01.001', 'part', (SELECT id FROM unit WHERE symbol = 'шт')),
    (20, 13, 'Сардельки говяжьи', 'Сардельки говяжьи', 440, 'АО «Велес»', 500, 'СО-01.002', 'part', (SELECT id FROM unit WHERE symbol = 'шт')),
    (21, 13, 'Сосиски молочные', 'Сосиски молочные', 330, 'ООО «Ромашка»', 350, 'СО-01.003', 'part', (SELECT id FROM unit WHERE symbol = 'шт')),
    (22, 13, 'Сардельки свиные', 'Сардельки свиные', 410, 'ООО «Мясной стандарт»', 500, 'СО-01.004', 'part', (SELECT id FROM unit WHERE symbol = 'шт')),
    (23, 13, 'Сосиски венские', 'Сосиски венские', 470, 'АО «Велес»', 400, 'СО-01.005', 'part', (SELECT id FROM unit WHERE symbol = 'шт')),
    (24, 14, 'Зельц белый', 'Зельц белый', 310, 'ООО «Традиция»', 400, 'ЗЛ-01.001', 'part', (SELECT id FROM unit WHERE symbol = 'шт')),
    (25, 14, 'Зельц красный', 'Зельц красный', 340, 'ООО «Традиция»', 400, 'ЗЛ-01.002', 'part', (SELECT id FROM unit WHERE symbol = 'шт')),
    (26, 14, 'Зельц домашний', 'Зельц домашний', 390, 'ИП «Мясной двор»', 500, 'ЗЛ-01.003', 'part', (SELECT id FROM unit WHERE symbol = 'шт')),
    (27, 14, 'Зельц с языком', 'Зельц с языком', 520, 'ООО «Традиция»', 400, 'ЗЛ-01.004', 'part', (SELECT id FROM unit WHERE symbol = 'шт')),
    (28, 14, 'Зельц свиной', 'Зельц свиной', 360, 'ИП «Мясной двор»', 500, 'ЗЛ-01.005', 'part', (SELECT id FROM unit WHERE symbol = 'шт')),
    (29, 15, 'Ливерная нежная', 'Колбаса ливерная нежная', 125, 'ООО «Традиция»', 300, 'ЛВ-01.004', 'part', (SELECT id FROM unit WHERE symbol = 'шт')),
    (30, 15, 'Ливерная печёночная ГОСТ', 'Колбаса ливерная печёночная ГОСТ', 145, 'АО «Велес»', 300, 'ЛВ-01.005', 'part', (SELECT id FROM unit WHERE symbol = 'шт')),
    (31, 16, 'Паштет печёночный', 'Паштет печёночный', 180, 'ООО «Традиция»', 250, 'ПШ-01.001', 'part', (SELECT id FROM unit WHERE symbol = 'шт')),
    (32, 16, 'Паштет сливочный', 'Паштет сливочный', 220, 'ООО «Ромашка»', 250, 'ПШ-01.002', 'part', (SELECT id FROM unit WHERE symbol = 'шт')),
    (33, 16, 'Паштет домашний', 'Паштет домашний', 260, 'ИП «Мясной двор»', 300, 'ПШ-01.003', 'part', (SELECT id FROM unit WHERE symbol = 'шт')),
    (34, 16, 'Паштет с грибами', 'Паштет с грибами', 290, 'ООО «Традиция»', 250, 'ПШ-01.004', 'part', (SELECT id FROM unit WHERE symbol = 'шт')),
    (35, 16, 'Паштет куриный', 'Паштет куриный', 210, 'ООО «Ромашка»', 250, 'ПШ-01.005', 'part', (SELECT id FROM unit WHERE symbol = 'шт')),
    (36, 17, 'Салями классическая', 'Салями классическая', 720, 'АО «Мясной край»', 300, 'СЛ-01.001', 'part', (SELECT id FROM unit WHERE symbol = 'шт')),
    (37, 17, 'Салями миланская', 'Салями миланская', 890, 'АО «Мясной край»', 300, 'СЛ-01.002', 'part', (SELECT id FROM unit WHERE symbol = 'шт')),
    (38, 17, 'Салями охотничья', 'Салями охотничья', 650, 'ООО «Дымовское»', 250, 'СЛ-01.003', 'part', (SELECT id FROM unit WHERE symbol = 'шт')),
    (39, 17, 'Салями венгерская', 'Салями венгерская', 940, 'ООО «Дымовское»', 300, 'СЛ-01.004', 'part', (SELECT id FROM unit WHERE symbol = 'шт')),
    (40, 17, 'Салями сырокопчёная', 'Салями сырокопчёная', 860, 'АО «Мясной край»', 300, 'СЛ-01.005', 'part', (SELECT id FROM unit WHERE symbol = 'шт')),
    (41, 18, 'Чоризо классическая', 'Чоризо классическая', 980, 'ООО «Дымовское»', 300, 'ЧР-01.001', 'part', (SELECT id FROM unit WHERE symbol = 'шт')),
    (42, 18, 'Чоризо острая', 'Чоризо острая', 1020, 'ООО «Дымовское»', 300, 'ЧР-01.002', 'part', (SELECT id FROM unit WHERE symbol = 'шт')),
    (43, 18, 'Чоризо с паприкой', 'Чоризо с паприкой', 1090, 'АО «Мясной край»', 300, 'ЧР-01.003', 'part', (SELECT id FROM unit WHERE symbol = 'шт')),
    (44, 18, 'Чоризо деревенская', 'Чоризо деревенская', 930, 'ООО «Копчёности»', 350, 'ЧР-01.004', 'part', (SELECT id FROM unit WHERE symbol = 'шт')),
    (45, 18, 'Чоризо мини', 'Чоризо мини', 760, 'ООО «Копчёности»', 250, 'ЧР-01.005', 'part', (SELECT id FROM unit WHERE symbol = 'шт')),
    (46, 19, 'Ветчина классическая', 'Ветчина классическая', 680, 'АО «Мясной край»', 500, 'ВТ-01.001', 'part', (SELECT id FROM unit WHERE symbol = 'шт')),
    (47, 19, 'Ветчина с пряностями', 'Ветчина с пряностями', 740, 'ООО «Мясной стандарт»', 500, 'ВТ-01.002', 'part', (SELECT id FROM unit WHERE symbol = 'шт')),
    (48, 19, 'Ветчина куриная', 'Ветчина куриная', 590, 'ООО «Ромашка»', 450, 'ВТ-01.003', 'part', (SELECT id FROM unit WHERE symbol = 'шт')),
    (49, 19, 'Ветчина запечённая', 'Ветчина запечённая', 820, 'АО «Мясной край»', 500, 'ВТ-01.004', 'part', (SELECT id FROM unit WHERE symbol = 'шт')),
    (50, 19, 'Ветчина с сыром', 'Ветчина с сыром', 790, 'ООО «Мясной стандарт»', 450, 'ВТ-01.005', 'part', (SELECT id FROM unit WHERE symbol = 'шт')),
    (51, 20, 'Карбонат классический', 'Карбонат классический', 760, 'АО «Мясной край»', 500, 'КБ-01.001', 'part', (SELECT id FROM unit WHERE symbol = 'шт')),
    (52, 20, 'Карбонат копчёный', 'Карбонат копчёный', 820, 'ООО «Дымовское»', 500, 'КБ-01.002', 'part', (SELECT id FROM unit WHERE symbol = 'шт')),
    (53, 20, 'Карбонат с чесноком', 'Карбонат с чесноком', 790, 'ООО «Копчёности»', 450, 'КБ-01.003', 'part', (SELECT id FROM unit WHERE symbol = 'шт')),
    (54, 20, 'Карбонат праздничный', 'Карбонат праздничный', 880, 'АО «Мясной край»', 500, 'КБ-01.004', 'part', (SELECT id FROM unit WHERE symbol = 'шт')),
    (55, 20, 'Карбонат фермерский', 'Карбонат фермерский', 720, 'ИП «Мясной двор»', 450, 'КБ-01.005', 'part', (SELECT id FROM unit WHERE symbol = 'шт'))
ON CONFLICT (id) DO UPDATE SET
    classifier_node_id = EXCLUDED.classifier_node_id,
    sku = EXCLUDED.sku,
    name = EXCLUDED.name,
    price = EXCLUDED.price,
    supplier = EXCLUDED.supplier,
    weight_gram = EXCLUDED.weight_gram,
    designation = EXCLUDED.designation,
    product_type_code = EXCLUDED.product_type_code,
    unit_id = EXCLUDED.unit_id;

SELECT sync_id_sequences();

-- Параметры для сырья, материалов, полуфабрикатов и наборов.
INSERT INTO parameter_definition (classifier_node_id, name, unit_id, value_type, sort_order)
SELECT v.classifier_node_id, v.name, u.id, v.value_type, v.sort_order
FROM (VALUES
    (21, 'Массовая доля влаги', '%', 'real', 1),
    (21, 'Срок хранения', 'сут', 'int', 2),
    (21, 'Температура хранения', '°C', 'real', 3),
    (24, 'Длина единицы', 'м', 'real', 1),
    (24, 'Количество в упаковке', 'шт', 'int', 2),
    (25, 'Выход полуфабриката', '%', 'real', 1),
    (25, 'Срок хранения', 'сут', 'int', 2),
    (26, 'Количество изделий', 'шт', 'int', 1),
    (26, 'Масса набора', 'кг', 'real', 2)
) v(classifier_node_id, name, symbol, value_type, sort_order)
JOIN unit u ON u.symbol = v.symbol
ON CONFLICT (classifier_node_id, name) DO UPDATE SET
    unit_id = EXCLUDED.unit_id,
    value_type = EXCLUDED.value_type,
    sort_order = EXCLUDED.sort_order;

INSERT INTO enum_definition (classifier_node_id, description) VALUES
    (21, 'Вид сырья'),
    (24, 'Тип упаковки'),
    (25, 'Тип полуфабриката'),
    (26, 'Комплектация набора')
ON CONFLICT (classifier_node_id) DO UPDATE SET description = EXCLUDED.description;

INSERT INTO enum_value (enum_definition_id, value_str, sort_order)
SELECT ed.id, v.value_str, v.sort_order
FROM enum_definition ed
JOIN (VALUES
    (21, 'Мясное сырьё', 1), (21, 'Молочный компонент', 2), (21, 'Специя или добавка', 3),
    (24, 'Полиамидная упаковка', 1), (24, 'Картонная упаковка', 2),
    (25, 'Фарш', 1), (25, 'Мясная смесь', 2),
    (26, 'Подарочный набор', 1), (26, 'Ассорти изделий', 2)
) v(classifier_node_id, value_str, sort_order)
  ON ed.classifier_node_id = v.classifier_node_id
WHERE NOT EXISTS (
    SELECT 1 FROM enum_value ev
    WHERE ev.enum_definition_id = ed.id AND ev.value_str = v.value_str
);

-- Поля параметров заполняются для всех товаров соответствующих классов.
INSERT INTO product_parameter_value (product_id, parameter_definition_id, value_int, value_real)
SELECT p.id, pd.id,
       CASE WHEN pd.value_type = 'int' THEN
           CASE WHEN pd.name = 'Срок хранения' THEN 30
                WHEN pd.name = 'Количество в упаковке' THEN 1
                WHEN pd.name = 'Количество изделий' THEN 2 END
       END,
       CASE WHEN pd.value_type = 'real' THEN
           CASE WHEN pd.name = 'Массовая доля влаги' THEN 68
                WHEN pd.name = 'Температура хранения' THEN 2
                WHEN pd.name = 'Длина единицы' THEN 1
                WHEN pd.name = 'Выход полуфабриката' THEN 98
                WHEN pd.name = 'Масса набора' THEN 1.15 END
       END
FROM product p
JOIN parameter_definition pd ON (
    pd.classifier_node_id = 21 AND p.classifier_node_id IN (22, 23)
    OR pd.classifier_node_id = 24 AND p.classifier_node_id = 24
    OR pd.classifier_node_id = 25 AND p.classifier_node_id = 25
    OR pd.classifier_node_id = 26 AND p.classifier_node_id = 26
)
ON CONFLICT (product_id, parameter_definition_id) DO UPDATE SET
    value_int = EXCLUDED.value_int, value_real = EXCLUDED.value_real,
    value_str = NULL, value_enum_id = NULL;

-- Характеристики соответствующих классов, чтобы карточки не оставались пустыми.
INSERT INTO product_attribute_value (product_id, enum_value_id)
SELECT p.id, ev.id
FROM product p
JOIN enum_definition ed ON (
    (ed.classifier_node_id = 21 AND p.classifier_node_id IN (22, 23))
    OR ed.classifier_node_id = p.classifier_node_id
)
JOIN enum_value ev ON ev.enum_definition_id = ed.id
WHERE ev.sort_order = CASE
    WHEN p.classifier_node_id IN (22, 23) THEN 1
    WHEN p.classifier_node_id = 24 THEN 1
    WHEN p.classifier_node_id = 25 THEN 1
    WHEN p.classifier_node_id = 26 THEN 1
END
AND NOT EXISTS (
    SELECT 1 FROM product_attribute_value pav
    WHERE pav.product_id = p.id AND pav.enum_value_id = ev.id
);

-- Заполняем параметры всех колбасных изделий, включая добавленные выше.
WITH RECURSIVE sausage_nodes AS (
    SELECT id, id AS root_id FROM classifier_node WHERE id IN (2, 3, 4)
    UNION ALL
    SELECT cn.id, sn.root_id
    FROM classifier_node cn
    JOIN sausage_nodes sn ON cn.parent_id = sn.id
)
INSERT INTO product_parameter_value (product_id, parameter_definition_id, value_str, value_int, value_real)
SELECT p.id, pd.id,
       CASE
           WHEN pd.name = 'Порода древесины' THEN 'бук'
           ELSE NULL
       END,
       CASE
           WHEN pd.name = 'Время варки' THEN CASE
               WHEN p.classifier_node_id IN (15, 16) THEN 65 ELSE 90 END
           WHEN pd.name = 'Выдержка после копчения' THEN 5
           WHEN pd.name = 'Выдержка посола' THEN 3
           WHEN pd.name = 'Срок годности' THEN 20
           ELSE NULL
       END,
       CASE
           WHEN pd.name = 'Температура варки' THEN CASE
               WHEN p.classifier_node_id IN (15, 16) THEN 75 ELSE 72 END
           WHEN pd.name = 'Диаметр батона' THEN CASE
               WHEN p.classifier_node_id IN (13, 14) THEN 32 ELSE 65 END
           WHEN pd.name = 'Содержание соли' THEN 2.4
           WHEN pd.name = 'Длительность копчения' THEN 8
           WHEN pd.name = 'Выход продукта' THEN 85
           WHEN pd.name = 'Массовая доля белка' THEN 12
           WHEN pd.name = 'Массовая доля жира' THEN 24
           WHEN pd.name = 'Температура хранения' THEN 2
           ELSE NULL
       END
FROM product p
JOIN sausage_nodes sn ON sn.id = p.classifier_node_id
JOIN parameter_definition pd ON (
    pd.classifier_node_id = 1 OR pd.classifier_node_id = sn.root_id
)
WHERE p.classifier_node_id IN (
    SELECT id FROM sausage_nodes
)
AND NOT EXISTS (
    SELECT 1 FROM product_parameter_value ppv
    WHERE ppv.product_id = p.id AND ppv.parameter_definition_id = pd.id
);

-- Характеристики всех колбас: оболочка и структура, а для копчёных также температура копчения.
INSERT INTO product_attribute_value (product_id, enum_value_id)
SELECT p.id, ev.id
FROM product p
JOIN enum_value ev ON (
    ev.enum_definition_id = 3
    OR (ev.enum_definition_id = 1 AND p.classifier_node_id IN (12, 13, 14, 15, 16))
    OR (ev.enum_definition_id = 2 AND p.classifier_node_id = 13)
    OR (ev.enum_definition_id = 4 AND p.classifier_node_id IN (17, 18))
)
WHERE p.classifier_node_id IN (12, 13, 14, 15, 16, 17, 18, 19, 20)
AND ev.sort_order = CASE
    WHEN ev.enum_definition_id = 3 THEN CASE
        WHEN p.classifier_node_id IN (17, 18) THEN 2 ELSE 5 END
    WHEN ev.enum_definition_id = 1 THEN CASE
        WHEN p.classifier_node_id IN (13, 14) THEN 1 ELSE 2 END
    WHEN ev.enum_definition_id = 2 THEN 1
    WHEN ev.enum_definition_id = 4 THEN 1
END
AND NOT EXISTS (
    SELECT 1 FROM product_attribute_value pav
    WHERE pav.product_id = p.id AND pav.enum_value_id = ev.id
);

SELECT refresh_aggregates();
UPDATE product
SET classifier_node_id = 11
WHERE id BETWEEN 51 AND 55
  AND name ILIKE '%Карбонат%';

INSERT INTO product (
    id, classifier_node_id, sku, name, price, supplier, weight_gram,
    designation, product_type_code, unit_id
) VALUES
    (56, 7, 'ВК-01.001', 'Колбаса варёно-копчёная классическая', 690, 'ООО «Дымовское»', 450, 'ВК-01.001', 'part', (SELECT id FROM unit WHERE symbol = 'шт')),
    (57, 7, 'ВК-01.002', 'Колбаса варёно-копчёная с чесноком', 740, 'АО «Мясной край»', 500, 'ВК-01.002', 'part', (SELECT id FROM unit WHERE symbol = 'шт')),
    (58, 7, 'ВК-01.003', 'Колбаса варёно-копчёная праздничная', 820, 'ООО «Копчёности»', 500, 'ВК-01.003', 'part', (SELECT id FROM unit WHERE symbol = 'шт')),
    (59, 7, 'ВК-01.004', 'Колбаса варёно-копчёная фермерская', 760, 'ИП «Мясной двор»', 450, 'ВК-01.004', 'part', (SELECT id FROM unit WHERE symbol = 'шт')),
    (60, 7, 'ВК-01.005', 'Колбаса варёно-копчёная с пряностями', 790, 'АО «Велес»', 500, 'ВК-01.005', 'part', (SELECT id FROM unit WHERE symbol = 'шт')),
    (61, 8, 'ПК-01.001', 'Колбаса полукопчёная охотничья', 610, 'ООО «Дымовское»', 400, 'ПК-01.001', 'part', (SELECT id FROM unit WHERE symbol = 'шт')),
    (62, 8, 'ПК-01.002', 'Колбаса полукопчёная московская', 680, 'АО «Мясной край»', 450, 'ПК-01.002', 'part', (SELECT id FROM unit WHERE symbol = 'шт')),
    (63, 8, 'ПК-01.003', 'Колбаса полукопчёная чесночная', 640, 'ООО «Копчёности»', 450, 'ПК-01.003', 'part', (SELECT id FROM unit WHERE symbol = 'шт')),
    (64, 8, 'ПК-01.004', 'Колбаса полукопчёная деревенская', 590, 'ИП «Мясной двор»', 500, 'ПК-01.004', 'part', (SELECT id FROM unit WHERE symbol = 'шт')),
    (65, 8, 'ПК-01.005', 'Колбаса полукопчёная с сыром', 720, 'ООО «Мясной стандарт»', 450, 'ПК-01.005', 'part', (SELECT id FROM unit WHERE symbol = 'шт')),
    (66, 20, 'БУ-01.001', 'Буженина классическая', 760, 'АО «Мясной край»', 500, 'БУ-01.001', 'part', (SELECT id FROM unit WHERE symbol = 'шт')),
    (67, 20, 'БУ-01.002', 'Буженина запечённая', 820, 'ООО «Мясной стандарт»', 500, 'БУ-01.002', 'part', (SELECT id FROM unit WHERE symbol = 'шт')),
    (68, 20, 'БУ-01.003', 'Буженина с чесноком', 790, 'ООО «Копчёности»', 450, 'БУ-01.003', 'part', (SELECT id FROM unit WHERE symbol = 'шт')),
    (69, 20, 'БУ-01.004', 'Буженина фермерская', 730, 'ИП «Мясной двор»', 500, 'БУ-01.004', 'part', (SELECT id FROM unit WHERE symbol = 'шт')),
    (70, 20, 'БУ-01.005', 'Буженина праздничная', 880, 'АО «Велес»', 550, 'БУ-01.005', 'part', (SELECT id FROM unit WHERE symbol = 'шт'))
ON CONFLICT (id) DO UPDATE SET
    classifier_node_id = EXCLUDED.classifier_node_id,
    sku = EXCLUDED.sku,
    name = EXCLUDED.name,
    price = EXCLUDED.price,
    supplier = EXCLUDED.supplier,
    weight_gram = EXCLUDED.weight_gram,
    designation = EXCLUDED.designation,
    product_type_code = EXCLUDED.product_type_code,
    unit_id = EXCLUDED.unit_id;

SELECT sync_id_sequences();

-- Значения всех параметров для новых и перенесённых изделий.
WITH RECURSIVE sausage_nodes AS (
    SELECT id, id AS root_id FROM classifier_node WHERE id IN (2, 3, 4)
    UNION ALL
    SELECT cn.id, sn.root_id
    FROM classifier_node cn
    JOIN sausage_nodes sn ON cn.parent_id = sn.id
)
INSERT INTO product_parameter_value (product_id, parameter_definition_id, value_str, value_int, value_real)
SELECT p.id, pd.id,
       CASE WHEN pd.name = 'Порода древесины' THEN 'бук' ELSE NULL END,
       CASE
           WHEN pd.name = 'Время варки' THEN 75
           WHEN pd.name = 'Выдержка после копчения' THEN 5
           WHEN pd.name = 'Выдержка посола' THEN 3
           WHEN pd.name = 'Срок годности' THEN 20
           ELSE NULL
       END,
       CASE
           WHEN pd.name = 'Температура варки' THEN 72
           WHEN pd.name = 'Диаметр батона' THEN 65
           WHEN pd.name = 'Содержание соли' THEN 2.4
           WHEN pd.name = 'Длительность копчения' THEN 8
           WHEN pd.name = 'Выход продукта' THEN 85
           WHEN pd.name = 'Массовая доля белка' THEN 12
           WHEN pd.name = 'Массовая доля жира' THEN 24
           WHEN pd.name = 'Температура хранения' THEN 2
           ELSE NULL
       END
FROM product p
JOIN sausage_nodes sn ON sn.id = p.classifier_node_id
JOIN parameter_definition pd ON pd.classifier_node_id IN (1, sn.root_id)
WHERE p.classifier_node_id IN (7, 8, 11, 20)
ON CONFLICT (product_id, parameter_definition_id) DO UPDATE SET
    value_str = EXCLUDED.value_str,
    value_int = EXCLUDED.value_int,
    value_real = EXCLUDED.value_real,
    value_enum_id = NULL;

-- Структура и оболочка для новых изделий.
INSERT INTO product_attribute_value (product_id, enum_value_id)
SELECT p.id, ev.id
FROM product p
JOIN enum_value ev ON (
    ev.enum_definition_id = 1 AND p.classifier_node_id IN (7, 8, 11, 20)
    OR ev.enum_definition_id = 3 AND p.classifier_node_id IN (7, 8, 11, 20)
)
WHERE p.classifier_node_id IN (7, 8, 11, 20)
  AND ev.sort_order = CASE
      WHEN ev.enum_definition_id = 1 THEN 2
      ELSE 5
  END
  AND NOT EXISTS (
      SELECT 1 FROM product_attribute_value pav
      WHERE pav.product_id = p.id AND pav.enum_value_id = ev.id
  );

SELECT refresh_aggregates();

-- Примеры вызова:
-- SELECT * FROM find_bom(15);                -- дерево набора на всю глубину
-- SELECT * FROM calc_bom(1, 1000);           -- сырьё и упаковка на 1000 батонов
-- SELECT * FROM calc_bom(1, 1000, 22);       -- только мясное сырьё
-- SELECT * FROM calc_bom_by_class(15, 100);  -- свод по классам ресурсов на 100 наборов

-- =====================================================
-- 20. Маршрутная технология
-- =====================================================

-- Классификатор операций (дерево, агрегация)
CREATE TABLE IF NOT EXISTS operation_class (
    id          SERIAL  PRIMARY KEY,
    parent_id   INTEGER REFERENCES operation_class(id) ON DELETE RESTRICT,
    name        TEXT    NOT NULL UNIQUE,
    sort_order  INTEGER NOT NULL DEFAULT 0
);

-- Группы рабочих центров: цех -> участок -> ГРЦ (дерево, агрегация)
CREATE TABLE IF NOT EXISTS work_center_group (
    id          SERIAL  PRIMARY KEY,
    parent_id   INTEGER REFERENCES work_center_group(id) ON DELETE RESTRICT,
    name        TEXT    NOT NULL UNIQUE,
    sort_order  INTEGER NOT NULL DEFAULT 0
);

-- Профессия и квалификация с часовой тарифной ставкой
CREATE TABLE IF NOT EXISTS profession (
    id           SERIAL        PRIMARY KEY,
    name         VARCHAR(128)  NOT NULL,
    grade        INTEGER       NOT NULL CHECK (grade BETWEEN 1 AND 8),
    hourly_rate  NUMERIC(10,2) NOT NULL CHECK (hourly_rate >= 0),
    UNIQUE (name, grade)
);

-- Инструмент и оснастка
CREATE TABLE IF NOT EXISTS tooling (
    id            SERIAL      PRIMARY KEY,
    designation   VARCHAR(64) NOT NULL UNIQUE,
    name          TEXT        NOT NULL,
    tooling_type  VARCHAR(8)  NOT NULL DEFAULT 'tool' CHECK (tooling_type IN ('tool', 'fixture'))
);

-- Маршрут (шапка техпроцесса); у изделия может быть несколько версий
CREATE TABLE IF NOT EXISTS route (
    id          SERIAL    PRIMARY KEY,
    product_id  INTEGER   NOT NULL REFERENCES product(id) ON DELETE CASCADE,
    route_no    INTEGER   NOT NULL DEFAULT 1,
    name        TEXT      NOT NULL,
    created_at  TIMESTAMP NOT NULL DEFAULT NOW(),
    UNIQUE (product_id, route_no)
);

-- Операция маршрута (композиция: без маршрута не существует).
-- time_norm — норма времени на 1 единицу изделия (в его ЕИ), в единице time_unit_id
CREATE TABLE IF NOT EXISTS route_operation (
    id                    SERIAL        PRIMARY KEY,
    route_id              INTEGER       NOT NULL REFERENCES route(id) ON DELETE CASCADE,
    position_no           INTEGER       NOT NULL,
    name                  TEXT          NOT NULL,
    operation_class_id    INTEGER       NOT NULL REFERENCES operation_class(id) ON DELETE RESTRICT,
    work_center_group_id  INTEGER       NOT NULL REFERENCES work_center_group(id) ON DELETE RESTRICT,
    profession_id         INTEGER       NOT NULL REFERENCES profession(id) ON DELETE RESTRICT,
    time_norm             NUMERIC(10,2) NOT NULL CHECK (time_norm > 0),
    time_unit_id          INTEGER       NOT NULL REFERENCES unit(id),
    UNIQUE (route_id, position_no)
);

-- Инструмент операции (связь через промежуточную таблицу с атрибутом quantity)
CREATE TABLE IF NOT EXISTS route_operation_tool (
    id                  SERIAL  PRIMARY KEY,
    route_operation_id  INTEGER NOT NULL REFERENCES route_operation(id) ON DELETE CASCADE,
    tooling_id          INTEGER NOT NULL REFERENCES tooling(id) ON DELETE RESTRICT,
    quantity            INTEGER NOT NULL DEFAULT 1 CHECK (quantity > 0),
    UNIQUE (route_operation_id, tooling_id)
);

-- Материалы и комплектующие операции: норма = quantity / per_quantity на единицу изделия маршрута
CREATE TABLE IF NOT EXISTS route_operation_material (
    id                  SERIAL        PRIMARY KEY,
    route_operation_id  INTEGER       NOT NULL REFERENCES route_operation(id) ON DELETE CASCADE,
    product_id          INTEGER       NOT NULL REFERENCES product(id) ON DELETE RESTRICT,
    quantity            NUMERIC(18,6) NOT NULL CHECK (quantity > 0),
    per_quantity        NUMERIC(18,6) NOT NULL DEFAULT 1 CHECK (per_quantity > 0),
    unit_id             INTEGER       NOT NULL REFERENCES unit(id),
    UNIQUE (route_operation_id, product_id)
);

CREATE INDEX IF NOT EXISTS ix_route_product ON route (product_id);
CREATE INDEX IF NOT EXISTS ix_route_operation_route ON route_operation (route_id, position_no);
CREATE INDEX IF NOT EXISTS ix_route_operation_material_product ON route_operation_material (product_id);

-- Норма времени должна быть в единице размерности «Время»
CREATE OR REPLACE FUNCTION check_route_operation_time_unit()
RETURNS TRIGGER AS $$
BEGIN
    IF NOT EXISTS (
        SELECT 1
        FROM unit u
        JOIN unit_dimension d ON d.id = u.dimension_id
        WHERE u.id = NEW.time_unit_id AND d.name = 'Время'
    ) THEN
        RAISE EXCEPTION 'Норма времени операции должна быть в единице времени (unit_id=%)', NEW.time_unit_id;
    END IF;
    RETURN NEW;
END;
$$ LANGUAGE plpgsql;

CREATE OR REPLACE TRIGGER trg_check_route_operation_time_unit
BEFORE INSERT OR UPDATE OF time_unit_id ON route_operation
FOR EACH ROW
EXECUTE FUNCTION check_route_operation_time_unit();

-- =====================================================
-- Начальные данные
-- =====================================================

-- Классы операций: 3 уровня
INSERT INTO operation_class (name, sort_order) VALUES
    ('Технологические операции', 0)
ON CONFLICT (name) DO NOTHING;

INSERT INTO operation_class (parent_id, name, sort_order)
SELECT p.id, v.name, v.sort_order
FROM (VALUES
    ('Подготовка сырья',    'Технологические операции', 1),
    ('Формовка',            'Технологические операции', 2),
    ('Термообработка',      'Технологические операции', 3),
    ('Контроль и упаковка', 'Технологические операции', 4)
) v(name, parent_name, sort_order)
JOIN operation_class p ON p.name = v.parent_name
ON CONFLICT (name) DO NOTHING;

INSERT INTO operation_class (parent_id, name, sort_order)
SELECT p.id, v.name, v.sort_order
FROM (VALUES
    ('Жиловка',                   'Подготовка сырья',    1),
    ('Куттерование',              'Подготовка сырья',    2),
    ('Шприцевание и клипсование', 'Формовка',            1),
    ('Варка',                     'Термообработка',      1),
    ('Копчение',                  'Термообработка',      2),
    ('Упаковка',                  'Контроль и упаковка', 1),
    ('Контроль качества',         'Контроль и упаковка', 2)
) v(name, parent_name, sort_order)
JOIN operation_class p ON p.name = v.parent_name
ON CONFLICT (name) DO NOTHING;

-- Группы рабочих центров: цех -> участки -> ГРЦ
INSERT INTO work_center_group (name, sort_order) VALUES
    ('Колбасный цех', 0)
ON CONFLICT (name) DO NOTHING;

INSERT INTO work_center_group (parent_id, name, sort_order)
SELECT p.id, v.name, v.sort_order
FROM (VALUES
    ('Участок подготовки сырья', 'Колбасный цех', 1),
    ('Участок формовки',         'Колбасный цех', 2),
    ('Участок термообработки',   'Колбасный цех', 3),
    ('Участок упаковки',         'Колбасный цех', 4)
) v(name, parent_name, sort_order)
JOIN work_center_group p ON p.name = v.parent_name
ON CONFLICT (name) DO NOTHING;

INSERT INTO work_center_group (parent_id, name, sort_order)
SELECT p.id, v.name, v.sort_order
FROM (VALUES
    ('ГРЦ жиловки',               'Участок подготовки сырья', 1),
    ('ГРЦ куттеров',              'Участок подготовки сырья', 2),
    ('ГРЦ шприцев-клипсаторов',   'Участок формовки',         1),
    ('ГРЦ термокамер',            'Участок термообработки',   1),
    ('ГРЦ упаковочных линий',     'Участок упаковки',         1),
    ('ГРЦ контроля',              'Участок упаковки',         2)
) v(name, parent_name, sort_order)
JOIN work_center_group p ON p.name = v.parent_name
ON CONFLICT (name) DO NOTHING;

-- Профессии
INSERT INTO profession (name, grade, hourly_rate) VALUES
    ('Жиловщик',                    3, 320),
    ('Оператор куттера',            4, 380),
    ('Оператор шприца-клипсатора',  4, 400),
    ('Термист',                     4, 420),
    ('Упаковщик',                   3, 300),
    ('Контролёр ОТК',               5, 450)
ON CONFLICT (name, grade) DO NOTHING;

-- Инструмент и оснастка
INSERT INTO tooling (designation, name, tooling_type) VALUES
    ('ИН-01.001', 'Нож жиловочный',                   'tool'),
    ('ИН-01.002', 'Ножи куттера (комплект)',          'tool'),
    ('ИН-01.003', 'Насадка шприца Ø60',               'tool'),
    ('ИН-01.004', 'Термощуп',                         'tool'),
    ('ОС-01.001', 'Матрица клипсатора',               'fixture'),
    ('ОС-01.002', 'Рама для термокамеры',             'fixture'),
    ('ОС-01.003', 'Контейнер для фарша',              'fixture')
ON CONFLICT (designation) DO NOTHING;

-- Маршруты (изделия берутся по обозначению; если изделия нет, строка пропускается)
INSERT INTO route (product_id, route_no, name)
SELECT p.id, 1, v.name
FROM (VALUES
    ('ПФ-01.001',    'Техпроцесс производства фарша «Докторский»'),
    ('КЛ-01.001',    'Техпроцесс производства батона 400 г'),
    ('КЛ-01.001-01', 'Техпроцесс производства батона 800 г'),
    ('ПК-01.003',    'Техпроцесс производства полукопчёной чесночной колбасы'),
    ('ПК-01.001',    'Техпроцесс производства полукопчёной охотничьей колбасы')
) v(designation, name)
JOIN product p ON p.designation = v.designation
ON CONFLICT (product_id, route_no) DO NOTHING;

-- Операции маршрутов (время на 1 единицу изделия)
INSERT INTO route_operation (route_id, position_no, name, operation_class_id,
                             work_center_group_id, profession_id, time_norm, time_unit_id)
SELECT r.id, v.position_no, v.name, oc.id, wc.id, pr.id, v.time_norm, u.id
FROM (VALUES
    ('ПФ-01.001',    1, 'Жиловка мяса',             'Жиловка',                   'ГРЦ жиловки',             'Жиловщик',                   6.00, 'мин'),
    ('ПФ-01.001',    2, 'Куттерование фарша',       'Куттерование',              'ГРЦ куттеров',            'Оператор куттера',           2.00, 'мин'),
    ('ПФ-01.001',    3, 'Контроль фарша',           'Контроль качества',         'ГРЦ контроля',            'Контролёр ОТК',              0.50, 'мин'),
    ('КЛ-01.001',    1, 'Шприцевание и клипсование','Шприцевание и клипсование', 'ГРЦ шприцев-клипсаторов', 'Оператор шприца-клипсатора', 1.50, 'мин'),
    ('КЛ-01.001',    2, 'Варка',                    'Варка',                     'ГРЦ термокамер',          'Термист',                    3.00, 'мин'),
    ('КЛ-01.001',    3, 'Упаковка',                 'Упаковка',                  'ГРЦ упаковочных линий',   'Упаковщик',                  1.00, 'мин'),
    ('КЛ-01.001-01', 1, 'Шприцевание и клипсование','Шприцевание и клипсование', 'ГРЦ шприцев-клипсаторов', 'Оператор шприца-клипсатора', 3.00, 'мин'),
    ('КЛ-01.001-01', 2, 'Варка',                    'Варка',                     'ГРЦ термокамер',          'Термист',                    5.00, 'мин'),
    ('КЛ-01.001-01', 3, 'Упаковка',                 'Упаковка',                  'ГРЦ упаковочных линий',   'Упаковщик',                  1.50, 'мин'),
    ('ПК-01.003',    1, 'Шприцевание и клипсование','Шприцевание и клипсование', 'ГРЦ шприцев-клипсаторов', 'Оператор шприца-клипсатора', 2.00, 'мин'),
    ('ПК-01.003',    2, 'Копчение',                 'Копчение',                  'ГРЦ термокамер',          'Термист',                    0.10, 'ч'),
    ('ПК-01.003',    3, 'Упаковка',                 'Упаковка',                  'ГРЦ упаковочных линий',   'Упаковщик',                  1.00, 'мин'),
    ('ПК-01.001',    1, 'Шприцевание и клипсование','Шприцевание и клипсование', 'ГРЦ шприцев-клипсаторов', 'Оператор шприца-клипсатора', 2.00, 'мин'),
    ('ПК-01.001',    2, 'Копчение',                 'Копчение',                  'ГРЦ термокамер',          'Термист',                    0.10, 'ч'),
    ('ПК-01.001',    3, 'Упаковка',                 'Упаковка',                  'ГРЦ упаковочных линий',   'Упаковщик',                  1.00, 'мин')
) v(designation, position_no, name, class_name, group_name, prof_name, time_norm, unit_symbol)
JOIN product p            ON p.designation = v.designation
JOIN route r              ON r.product_id = p.id AND r.route_no = 1
JOIN operation_class oc   ON oc.name = v.class_name
JOIN work_center_group wc ON wc.name = v.group_name
JOIN profession pr        ON pr.name = v.prof_name
JOIN unit u               ON u.symbol = v.unit_symbol
ON CONFLICT (route_id, position_no) DO NOTHING;

-- Инструмент операций
INSERT INTO route_operation_tool (route_operation_id, tooling_id, quantity)
SELECT ro.id, t.id, v.quantity
FROM (VALUES
    ('ПФ-01.001',    1, 'ИН-01.001', 2),
    ('ПФ-01.001',    2, 'ИН-01.002', 1),
    ('ПФ-01.001',    3, 'ИН-01.004', 1),
    ('КЛ-01.001',    1, 'ИН-01.003', 1),
    ('КЛ-01.001',    1, 'ОС-01.001', 1),
    ('КЛ-01.001',    2, 'ОС-01.002', 4),
    ('КЛ-01.001',    2, 'ИН-01.004', 1),
    ('КЛ-01.001-01', 1, 'ИН-01.003', 1),
    ('КЛ-01.001-01', 2, 'ОС-01.002', 6),
    ('ПК-01.003',    2, 'ОС-01.002', 4)
) v(designation, position_no, tool_designation, quantity)
JOIN product p          ON p.designation = v.designation
JOIN route r            ON r.product_id = p.id AND r.route_no = 1
JOIN route_operation ro ON ro.route_id = r.id AND ro.position_no = v.position_no
JOIN tooling t          ON t.designation = v.tool_designation
ON CONFLICT (route_operation_id, tooling_id) DO NOTHING;

-- Материалы и комплектующие операций (нормы согласованы с рецептурой из bom_item)
INSERT INTO route_operation_material (route_operation_id, product_id, quantity, per_quantity, unit_id)
SELECT ro.id, m.id, v.quantity, v.per_quantity, u.id
FROM (VALUES
    ('ПФ-01.001',    1, 'СР-01.001',  25,   100, 'кг'),
    ('ПФ-01.001',    1, 'СР-01.002',  70,   100, 'кг'),
    ('ПФ-01.001',    2, 'СР-02.001',  2,    100, 'кг'),
    ('ПФ-01.001',    2, 'СР-02.002',  2100, 100, 'г'),
    ('ПФ-01.001',    2, 'СР-02.003',  50,   100, 'г'),
    ('КЛ-01.001',    1, 'ПФ-01.001',  440,  1,   'г'),
    ('КЛ-01.001',    1, 'УП-01.001',  32,   1,   'см'),
    ('КЛ-01.001',    1, 'УП-01.002',  2,    1,   'шт'),
    ('КЛ-01.001-01', 1, 'ПФ-01.001',  880,  1,   'г'),
    ('КЛ-01.001-01', 1, 'УП-01.001',  55,   1,   'см'),
    ('КЛ-01.001-01', 1, 'УП-01.002',  2,    1,   'шт'),
    ('ПК-01.003',    1, 'ПФ-01.001',  380,  1,   'г'),
    ('ПК-01.003',    1, 'УП-01.001',  30,   1,   'см'),
    ('ПК-01.003',    1, 'УП-01.002',  2,    1,   'шт'),
    ('ПК-01.001',    1, 'ПФ-01.001',  360,  1,   'г'),
    ('ПК-01.001',    1, 'УП-01.001',  28,   1,   'см'),
    ('ПК-01.001',    1, 'УП-01.002',  2,    1,   'шт')
) v(designation, position_no, material_designation, quantity, per_quantity, unit_symbol)
JOIN product p          ON p.designation = v.designation
JOIN route r            ON r.product_id = p.id AND r.route_no = 1
JOIN route_operation ro ON ro.route_id = r.id AND ro.position_no = v.position_no
JOIN product m          ON m.designation = v.material_designation
JOIN unit u             ON u.symbol = v.unit_symbol
ON CONFLICT (route_operation_id, product_id) DO NOTHING;

-- =====================================================
-- 21. Правила для маршрутов
-- =====================================================

-- Маршрут нельзя создать (или перенести) на изделие, которое не изготавливается
CREATE OR REPLACE FUNCTION check_route_product()
RETURNS TRIGGER AS $$
DECLARE
    v_type product_type%ROWTYPE;
BEGIN
    SELECT pt.* INTO v_type
    FROM product p
    JOIN product_type pt ON pt.code = p.product_type_code
    WHERE p.id = NEW.product_id;

    IF NOT v_type.can_have_bom THEN
        RAISE EXCEPTION 'Для изделия типа «%» маршрут не создаётся: оно не изготавливается', v_type.name;
    END IF;

    RETURN NEW;
END;
$$ LANGUAGE plpgsql;

CREATE OR REPLACE TRIGGER trg_check_route_product
BEFORE INSERT OR UPDATE OF product_id ON route
FOR EACH ROW
EXECUTE FUNCTION check_route_product();

-- Изделию с маршрутом нельзя сменить тип на неизготавливаемый
CREATE OR REPLACE FUNCTION check_product_type_routes()
RETURNS TRIGGER AS $$
BEGIN
    IF NOT (SELECT can_have_bom FROM product_type WHERE code = NEW.product_type_code)
       AND EXISTS (SELECT 1 FROM route WHERE product_id = NEW.id) THEN
        RAISE EXCEPTION 'У изделия % есть маршрут, тип «%» недопустим', NEW.id, NEW.product_type_code;
    END IF;

    RETURN NEW;
END;
$$ LANGUAGE plpgsql;

CREATE OR REPLACE TRIGGER trg_check_product_type_routes
BEFORE UPDATE OF product_type_code ON product
FOR EACH ROW
EXECUTE FUNCTION check_product_type_routes();

-- =====================================================
-- 22. Анализ технологичности и калькуляция
-- =====================================================

-- ROUTE_V9_FUNCTIONS_BEGIN
ALTER TABLE route_operation
    ADD COLUMN IF NOT EXISTS setup_time NUMERIC(10,2) NOT NULL DEFAULT 0 CHECK (setup_time >= 0),
    ADD COLUMN IF NOT EXISTS result_state TEXT NOT NULL DEFAULT '';

ALTER TABLE route_operation_material
    ADD COLUMN IF NOT EXISTS source_operation_id INTEGER
        CONSTRAINT fk_route_material_source_operation REFERENCES route_operation(id)
        DEFERRABLE INITIALLY DEFERRED;

CREATE INDEX IF NOT EXISTS ix_route_material_source_operation
    ON route_operation_material (source_operation_id) WHERE source_operation_id IS NOT NULL;

CREATE OR REPLACE FUNCTION check_route_material_dependency()
RETURNS TRIGGER AS $$
DECLARE
    v_route INTEGER;
    v_position INTEGER;
    v_product INTEGER;
BEGIN
    SELECT ro.route_id, ro.position_no, r.product_id
      INTO v_route, v_position, v_product
    FROM route_operation ro JOIN route r ON r.id = ro.route_id
    WHERE ro.id = NEW.route_operation_id;

    IF NEW.source_operation_id IS NULL AND NEW.product_id = v_product THEN
        RAISE EXCEPTION 'Изделие маршрута можно указать только как результат предыдущей операции'
            USING ERRCODE = '23514';
    ELSIF NEW.source_operation_id IS NOT NULL AND (
        NEW.product_id <> v_product OR NOT EXISTS (
            SELECT 1 FROM route_operation source
            WHERE source.id = NEW.source_operation_id
              AND source.route_id = v_route AND source.position_no < v_position
        )
    ) THEN
        RAISE EXCEPTION 'Источник материала должен быть предыдущей операцией того же маршрута; ресурс — изделием маршрута'
            USING ERRCODE = '23514';
    END IF;
    RETURN NEW;
END;
$$ LANGUAGE plpgsql;

CREATE OR REPLACE TRIGGER trg_check_route_material_dependency
BEFORE INSERT OR UPDATE OF route_operation_id, product_id, source_operation_id ON route_operation_material
FOR EACH ROW EXECUTE FUNCTION check_route_material_dependency();

CREATE OR REPLACE FUNCTION check_route_operation_dependency()
RETURNS TRIGGER AS $$
BEGIN
    IF EXISTS (
        SELECT 1 FROM route_operation_material m
        JOIN route_operation consumer ON consumer.id = m.route_operation_id
        LEFT JOIN route_operation source ON source.id = m.source_operation_id
        JOIN route r ON r.id = consumer.route_id
        WHERE (consumer.id = NEW.id OR source.id = NEW.id)
          AND CASE WHEN m.source_operation_id IS NULL THEN m.product_id = r.product_id
                   ELSE source.route_id <> consumer.route_id OR source.position_no >= consumer.position_no
                        OR m.product_id <> r.product_id END
    ) THEN
        RAISE EXCEPTION 'Операцию-источник нельзя расположить после потребляющей операции или в другом маршруте'
            USING ERRCODE = '23514';
    END IF;
    RETURN NULL;
END;
$$ LANGUAGE plpgsql;

-- Проверяются конечные позиции после двухфазной перенумерации операций.
DROP TRIGGER IF EXISTS trg_check_route_operation_dependency ON route_operation;
CREATE CONSTRAINT TRIGGER trg_check_route_operation_dependency
AFTER UPDATE OF position_no, route_id ON route_operation
DEFERRABLE INITIALLY DEFERRED
FOR EACH ROW EXECUTE FUNCTION check_route_operation_dependency();

CREATE OR REPLACE FUNCTION reject_production_route_cycle(p_path INTEGER[])
RETURNS BOOLEAN AS $$
BEGIN
    RAISE EXCEPTION 'Цикл производственных зависимостей: %', array_to_string(p_path, ' → ')
        USING ERRCODE = '23514';
END;
$$ LANGUAGE plpgsql IMMUTABLE;

-- Если один компонент указан и в BOM, и во входах операций родителя, маршрут задаёт его производственный объём.
CREATE OR REPLACE FUNCTION production_route_items(p_id_prod INTEGER, p_q NUMERIC, p_route_no INTEGER)
RETURNS TABLE (lvl INTEGER, product_id INTEGER, qty NUMERIC, unit_id INTEGER, path INTEGER[],
               route_id INTEGER, route_no INTEGER, from_route BOOLEAN) AS $$
    WITH RECURSIVE selected_route AS MATERIALIZED (
        SELECT DISTINCT ON (r.product_id) r.id, r.product_id, r.route_no
        FROM route r
        WHERE r.product_id <> p_id_prod OR p_route_no IS NULL OR r.route_no = p_route_no
        ORDER BY r.product_id, r.route_no DESC
    ), items AS (
        SELECT 0 AS lvl, p.id AS product_id, p_q AS qty, p.unit_id, ARRAY[p.id] AS path,
               r.id AS route_id, r.route_no, FALSE AS from_route
        FROM product p LEFT JOIN selected_route r ON r.product_id = p.id WHERE p.id = p_id_prod
        UNION ALL
        SELECT i.lvl + 1, d.product_id, i.qty * d.norm, d.unit_id, i.path || d.product_id,
               r.id, r.route_no, d.from_route
        FROM items i
        CROSS JOIN LATERAL (
            WITH operation_inputs AS (
                SELECT m.product_id, COALESCE(p.unit_id, m.unit_id) AS unit_id,
                       SUM(unit_convert(m.quantity / m.per_quantity, m.unit_id, COALESCE(p.unit_id, m.unit_id))) AS norm
                FROM route_operation ro
                JOIN route_operation_material m ON m.route_operation_id = ro.id
                JOIN product p ON p.id = m.product_id
                WHERE ro.route_id = i.route_id AND m.source_operation_id IS NULL
                GROUP BY m.product_id, COALESCE(p.unit_id, m.unit_id)
            )
            SELECT m.product_id, m.unit_id, m.norm, TRUE AS from_route FROM operation_inputs m
            UNION ALL
            SELECT b.component_id, COALESCE(p.unit_id, b.unit_id),
                   unit_convert(b.quantity / b.per_quantity, b.unit_id, COALESCE(p.unit_id, b.unit_id)), FALSE
            FROM bom_effective(i.product_id) b JOIN product p ON p.id = b.component_id
            WHERE NOT EXISTS (SELECT 1 FROM operation_inputs m WHERE m.product_id = b.component_id)
        ) d
        LEFT JOIN selected_route r ON r.product_id = d.product_id
        WHERE CASE WHEN d.product_id = ANY(i.path)
                   THEN reject_production_route_cycle(i.path || d.product_id) ELSE TRUE END
    )
    SELECT i.* FROM items i;
$$ LANGUAGE sql STABLE;

-- Партия начинается один раз для каждого изделия, даже если оно встречается в нескольких ветках.
CREATE OR REPLACE FUNCTION find_route_deep(p_id_prod INTEGER, p_q DOUBLE PRECISION, p_route_no INTEGER)
RETURNS TABLE (
    lvl                INTEGER,
    product_id         INTEGER,
    designation        VARCHAR,
    product_name       TEXT,
    route_no           INTEGER,
    position_no        INTEGER,
    operation_name     TEXT,
    operation_class    TEXT,
    work_center_group  TEXT,
    profession         TEXT,
    grade              INTEGER,
    hourly_rate        NUMERIC,
    time_norm          NUMERIC,
    time_unit          VARCHAR,
    qty                NUMERIC,
    qty_unit           VARCHAR,
    hours              NUMERIC,
    labor_cost         NUMERIC,
    setup_time         NUMERIC,
    result_state       TEXT,
    operation_id       INTEGER
) AS $$
    WITH items AS (
        SELECT g.*, ROW_NUMBER() OVER (PARTITION BY g.product_id ORDER BY g.path, g.unit_id) = 1 AS include_setup
        FROM production_route_items(p_id_prod, p_q::NUMERIC, p_route_no) g
    )
    SELECT
        i.lvl,
        i.product_id,
        p.designation,
        p.name,
        i.route_no,
        ro.position_no,
        ro.name,
        oc.name,
        wg.name,
        pr.name::TEXT,
        pr.grade,
        pr.hourly_rate,
        ro.time_norm,
        tu.symbol,
        i.qty,
        qu.symbol,
        timing.hours,
        ROUND(timing.hours * pr.hourly_rate, 2),
        ro.setup_time,
        ro.result_state,
        ro.id
    FROM items i
    JOIN product p              ON p.id = i.product_id
    JOIN route_operation ro     ON ro.route_id = i.route_id
    JOIN operation_class oc     ON oc.id = ro.operation_class_id
    JOIN work_center_group wg   ON wg.id = ro.work_center_group_id
    JOIN profession pr          ON pr.id = ro.profession_id
    JOIN unit tu                ON tu.id = ro.time_unit_id
    LEFT JOIN unit qu           ON qu.id = i.unit_id
    CROSS JOIN LATERAL (
        SELECT unit_convert(ro.time_norm * i.qty + CASE WHEN i.include_setup THEN ro.setup_time ELSE 0 END,
                            ro.time_unit_id, (SELECT u.id FROM unit u WHERE u.symbol = 'ч')) AS hours
    ) timing
    ORDER BY i.path, ro.position_no;
$$ LANGUAGE sql STABLE;

CREATE OR REPLACE FUNCTION find_route_deep(p_id_prod INTEGER)
RETURNS TABLE (
    lvl INTEGER, product_id INTEGER, designation VARCHAR, product_name TEXT,
    route_no INTEGER, position_no INTEGER, operation_name TEXT, operation_class TEXT,
    work_center_group TEXT, profession TEXT, grade INTEGER, hourly_rate NUMERIC,
    time_norm NUMERIC, time_unit VARCHAR, qty NUMERIC, qty_unit VARCHAR, hours NUMERIC, labor_cost NUMERIC
) AS $$
    SELECT r.lvl, r.product_id, r.designation, r.product_name, r.route_no, r.position_no,
           r.operation_name, r.operation_class, r.work_center_group, r.profession, r.grade,
           r.hourly_rate, r.time_norm, r.time_unit, r.qty, r.qty_unit, r.hours, r.labor_cost
    FROM find_route_deep(p_id_prod, 1, NULL) r;
$$ LANGUAGE sql STABLE;

CREATE OR REPLACE FUNCTION find_no_route(p_id_prod INTEGER, p_route_no INTEGER)
RETURNS TABLE (lvl INTEGER, product_id INTEGER, designation VARCHAR, product_name TEXT,
               qty NUMERIC, qty_unit VARCHAR) AS $$
    SELECT i.lvl, p.id, p.designation, p.name, i.qty, u.symbol
    FROM production_route_items(p_id_prod, 1, p_route_no) i
    JOIN product p ON p.id = i.product_id
    JOIN product_type pt ON pt.code = p.product_type_code
    LEFT JOIN unit u ON u.id = i.unit_id
    WHERE pt.can_have_bom AND NOT EXISTS (SELECT 1 FROM route_operation ro WHERE ro.route_id = i.route_id)
    ORDER BY i.path;
$$ LANGUAGE sql STABLE;

CREATE OR REPLACE FUNCTION find_no_route(p_id_prod INTEGER)
RETURNS TABLE (lvl INTEGER, product_id INTEGER, designation VARCHAR, product_name TEXT,
               qty NUMERIC, qty_unit VARCHAR) AS $$
    SELECT * FROM find_no_route(p_id_prod, NULL);
$$ LANGUAGE sql STABLE;

-- Потребность в трудовых ресурсах на p_q изделий: часы и стоимость по профессиям
CREATE OR REPLACE FUNCTION calc_labor(p_id_prod INTEGER, p_q DOUBLE PRECISION, p_route_no INTEGER)
RETURNS TABLE (
    profession   TEXT,
    grade        INTEGER,
    hourly_rate  NUMERIC,
    total_hours  NUMERIC,
    total_cost   NUMERIC
) AS $$
    SELECT r.profession, r.grade, r.hourly_rate,
           ROUND(SUM(r.hours), 4),
           ROUND(SUM(r.hours * r.hourly_rate), 2)
    FROM find_route_deep(p_id_prod, p_q, p_route_no) r
    GROUP BY r.profession, r.grade, r.hourly_rate
    ORDER BY r.profession, r.grade;
$$ LANGUAGE sql STABLE;

CREATE OR REPLACE FUNCTION calc_labor(p_id_prod INTEGER, p_q DOUBLE PRECISION DEFAULT 1)
RETURNS TABLE (profession TEXT, grade INTEGER, hourly_rate NUMERIC, total_hours NUMERIC, total_cost NUMERIC) AS $$
    SELECT * FROM calc_labor(p_id_prod, p_q, NULL);
$$ LANGUAGE sql STABLE;

CREATE OR REPLACE FUNCTION mr_q(p_id_to INTEGER, p_q DOUBLE PRECISION DEFAULT 1)
RETURNS TABLE (
    component_id INTEGER, designation VARCHAR, name TEXT, classifier_node_id INTEGER,
    class_name TEXT, product_type_code VARCHAR, total_quantity NUMERIC, unit VARCHAR, total_cost NUMERIC
) AS $$
    SELECT p.id, p.designation, p.name, p.classifier_node_id, cn.name, p.product_type_code,
           trim_scale(norm.quantity), u.symbol,
           CASE WHEN m.source_operation_id IS NULL THEN ROUND(norm.quantity * p.price, 2) ELSE 0 END
    FROM route_operation_material m
    JOIN product p ON p.id = m.product_id
    JOIN classifier_node cn ON cn.id = p.classifier_node_id
    JOIN unit u ON u.id = COALESCE(p.unit_id, m.unit_id)
    CROSS JOIN LATERAL (SELECT unit_convert(m.quantity * p_q::NUMERIC / m.per_quantity, m.unit_id, u.id) AS quantity) norm
    WHERE m.route_operation_id = p_id_to
    ORDER BY p.name, p.id;
$$ LANGUAGE sql STABLE;

CREATE OR REPLACE FUNCTION route_material_tree(p_product_id INTEGER, p_q NUMERIC, p_path INTEGER[], p_route_no INTEGER)
RETURNS TABLE (component_id INTEGER, total_quantity NUMERIC, unit_id INTEGER) AS $$
DECLARE
    item RECORD;
BEGIN
    IF p_product_id = ANY(p_path) THEN
        RAISE EXCEPTION 'Цикл материалов маршрута для изделия %', p_product_id;
    END IF;
    FOR item IN
        SELECT m.product_id, COALESCE(p.unit_id, m.unit_id) AS unit_id,
               unit_convert(m.quantity * p_q / m.per_quantity, m.unit_id, COALESCE(p.unit_id, m.unit_id)) AS quantity
        FROM route r
        JOIN route_operation ro ON ro.route_id = r.id
        JOIN route_operation_material m ON m.route_operation_id = ro.id
        JOIN product p ON p.id = m.product_id
        WHERE r.product_id = p_product_id AND m.source_operation_id IS NULL
          AND r.route_no = COALESCE(p_route_no, (SELECT MAX(r2.route_no) FROM route r2 WHERE r2.product_id = p_product_id))
    LOOP
        IF EXISTS (
            SELECT 1 FROM route r JOIN route_operation ro ON ro.route_id = r.id
            WHERE r.product_id = item.product_id
              AND r.route_no = (SELECT MAX(r2.route_no) FROM route r2 WHERE r2.product_id = item.product_id)
        ) THEN
            RETURN QUERY SELECT * FROM route_material_tree(item.product_id, item.quantity, p_path || p_product_id, NULL);
        ELSE
            RETURN QUERY SELECT item.product_id, item.quantity, item.unit_id;
        END IF;
    END LOOP;
END;
$$ LANGUAGE plpgsql STABLE;

CREATE OR REPLACE FUNCTION route_material_tree(p_product_id INTEGER, p_q NUMERIC, p_path INTEGER[])
RETURNS TABLE (component_id INTEGER, total_quantity NUMERIC, unit_id INTEGER) AS $$
    SELECT * FROM route_material_tree(p_product_id, p_q, p_path, NULL);
$$ LANGUAGE sql STABLE;

CREATE OR REPLACE FUNCTION sum_mr(p_id_prod INTEGER, p_q DOUBLE PRECISION, p_route_no INTEGER)
RETURNS TABLE (
    component_id INTEGER, designation VARCHAR, name TEXT, classifier_node_id INTEGER,
    class_name TEXT, product_type_code VARCHAR, total_quantity NUMERIC, unit VARCHAR, total_cost NUMERIC
) AS $$
    SELECT p.id, p.designation, p.name, p.classifier_node_id, cn.name, p.product_type_code,
           trim_scale(SUM(t.qty)), u.symbol, ROUND(SUM(t.qty) * p.price, 2)
    FROM production_route_items(p_id_prod, p_q::NUMERIC, p_route_no) t
    JOIN product p ON p.id = t.product_id
    JOIN classifier_node cn ON cn.id = p.classifier_node_id
    JOIN unit u ON u.id = t.unit_id
    WHERE t.from_route AND NOT EXISTS (SELECT 1 FROM route_operation ro WHERE ro.route_id = t.route_id)
    GROUP BY p.id, cn.name, u.id, u.symbol
    ORDER BY cn.name, p.name;
$$ LANGUAGE sql STABLE;

CREATE OR REPLACE FUNCTION sum_mr(p_id_prod INTEGER, p_q DOUBLE PRECISION DEFAULT 1)
RETURNS TABLE (
    component_id INTEGER, designation VARCHAR, name TEXT, classifier_node_id INTEGER,
    class_name TEXT, product_type_code VARCHAR, total_quantity NUMERIC, unit VARCHAR, total_cost NUMERIC
) AS $$
    SELECT * FROM sum_mr(p_id_prod, p_q, NULL);
$$ LANGUAGE sql STABLE;

CREATE OR REPLACE FUNCTION route_operations_report(p_id_prod INTEGER, p_q DOUBLE PRECISION, p_route_no INTEGER)
RETURNS TABLE (
    product_name TEXT, route_no INTEGER, position_no INTEGER, operation_name TEXT, operation_class TEXT,
    tooling TEXT, materials TEXT, total_cost NUMERIC
) AS $$
    SELECT r.product_name, r.route_no, r.position_no, r.operation_name, r.operation_class,
           COALESCE((SELECT string_agg(t.designation || ' — ' || t.name || ' × ' || rt.quantity, ', ' ORDER BY t.designation)
                     FROM route_operation_tool rt JOIN tooling t ON t.id = rt.tooling_id
                     WHERE rt.route_operation_id = r.operation_id), '—'),
           COALESCE((SELECT string_agg(
                                p.name || CASE WHEN source.id IS NULL THEN '' ELSE
                                    ' (после оп. ' || source.position_no || ': ' || COALESCE(NULLIF(source.result_state, ''), source.name) || ')'
                                END || ' — ' || trim_scale(m.quantity) || ' ' || u.symbol || ' на ' || trim_scale(m.per_quantity),
                                ', ' ORDER BY p.name)
                     FROM route_operation_material m JOIN product p ON p.id = m.product_id JOIN unit u ON u.id = m.unit_id
                     LEFT JOIN route_operation source ON source.id = m.source_operation_id
                     WHERE m.route_operation_id = r.operation_id), '—'),
           r.labor_cost + COALESCE((SELECT SUM(mr.total_cost) FROM mr_q(r.operation_id, r.qty::DOUBLE PRECISION) mr), 0)
    FROM find_route_deep(p_id_prod, p_q, p_route_no) r;
$$ LANGUAGE sql STABLE;

CREATE OR REPLACE FUNCTION route_operations_report(p_id_prod INTEGER, p_q DOUBLE PRECISION DEFAULT 1)
RETURNS TABLE (
    product_name TEXT, route_no INTEGER, position_no INTEGER, operation_name TEXT, operation_class TEXT,
    tooling TEXT, materials TEXT, total_cost NUMERIC
) AS $$
    SELECT * FROM route_operations_report(p_id_prod, p_q, NULL);
$$ LANGUAGE sql STABLE;

-- Калькуляция: материалы + труд на p_q изделий и себестоимость единицы
CREATE OR REPLACE FUNCTION calc_cost(p_id_prod INTEGER, p_q DOUBLE PRECISION, p_route_no INTEGER)
RETURNS TABLE (
    material_cost  NUMERIC,
    labor_cost     NUMERIC,
    total_cost     NUMERIC,
    unit_cost      NUMERIC
) AS $$
    SELECT m.v + b.v, l.v, m.v + b.v + l.v, ROUND((m.v + b.v + l.v) / p_q::NUMERIC, 2)
    FROM (SELECT COALESCE(SUM(c.total_cost), 0) AS v FROM sum_mr(p_id_prod, p_q, p_route_no) c) m,
         (SELECT COALESCE(SUM(c.total_cost), 0) AS v FROM calc_bom(p_id_prod, p_q) c) b,
         (SELECT COALESCE(SUM(l.total_cost), 0) AS v FROM calc_labor(p_id_prod, p_q, p_route_no) l) l;
$$ LANGUAGE sql STABLE;

CREATE OR REPLACE FUNCTION calc_cost(p_id_prod INTEGER, p_q DOUBLE PRECISION DEFAULT 1)
RETURNS TABLE (material_cost NUMERIC, labor_cost NUMERIC, total_cost NUMERIC, unit_cost NUMERIC) AS $$
    SELECT * FROM calc_cost(p_id_prod, p_q, NULL);
$$ LANGUAGE sql STABLE;
-- ROUTE_V9_FUNCTIONS_END

-- CONFIGURATION_V10_BEGIN
CREATE TABLE configuration_template (
    product_id INTEGER PRIMARY KEY REFERENCES product(id) ON DELETE CASCADE,
    parameters JSONB NOT NULL CHECK (jsonb_typeof(parameters) = 'array')
);

CREATE TABLE configuration_rule (
    id SERIAL PRIMARY KEY,
    product_id INTEGER NOT NULL REFERENCES configuration_template(product_id) ON DELETE CASCADE,
    name TEXT NOT NULL CHECK (btrim(name) <> ''),
    expression JSONB NOT NULL CHECK (jsonb_typeof(expression) = 'object')
);
CREATE INDEX configuration_rule_product_idx ON configuration_rule(product_id);

CREATE TABLE configuration_variant (
    id SERIAL PRIMARY KEY,
    product_id INTEGER NOT NULL REFERENCES configuration_template(product_id) ON DELETE RESTRICT,
    parameters JSONB NOT NULL CHECK (jsonb_typeof(parameters) = 'object'),
    created_at TIMESTAMPTZ NOT NULL DEFAULT now(),
    UNIQUE (id, product_id)
);
CREATE INDEX configuration_variant_product_idx ON configuration_variant(product_id);

CREATE TABLE customer_order (
    id SERIAL PRIMARY KEY,
    number TEXT NOT NULL UNIQUE CHECK (btrim(number) <> '' AND number ~ '^ЗК-[0-9]{4}-[0-9]{4,}$'),
    organization TEXT NOT NULL CHECK (btrim(organization) <> ''),
    contact TEXT NOT NULL CHECK (btrim(contact) <> ''),
    contact_info TEXT NOT NULL CHECK (
        contact_info ~ '^[^[:space:]@]+@[^[:space:]@]+\.[^[:space:]@]+$' OR
        (contact_info ~ '^[0-9 ()+-]+$' AND
         length(regexp_replace(contact_info, '[^0-9]', '', 'g')) BETWEEN 10 AND 15)
    ),
    due_date DATE NOT NULL,
    status TEXT NOT NULL DEFAULT 'new' CHECK (status IN ('new', 'in_progress')),
    user_id INTEGER,
    created_at TIMESTAMPTZ NOT NULL DEFAULT now()
);

CREATE FUNCTION check_customer_order()
RETURNS TRIGGER LANGUAGE plpgsql AS $$
BEGIN
    IF NEW.due_date < CURRENT_DATE THEN
        RAISE EXCEPTION 'Срок изготовления не может быть раньше сегодняшней даты';
    END IF;
    IF btrim(NEW.organization) = '' THEN
        RAISE EXCEPTION 'Укажите организацию';
    END IF;
    IF btrim(NEW.contact) = '' THEN
        RAISE EXCEPTION 'Укажите контактное лицо';
    END IF;
    RETURN NEW;
END;
$$;

CREATE TRIGGER customer_order_check
BEFORE INSERT OR UPDATE ON customer_order
FOR EACH ROW EXECUTE FUNCTION check_customer_order();

CREATE TABLE customer_order_line (
    id SERIAL PRIMARY KEY,
    order_id INTEGER NOT NULL REFERENCES customer_order(id) ON DELETE CASCADE,
    product_id INTEGER NOT NULL REFERENCES product(id) ON DELETE RESTRICT,
    variant_id INTEGER,
    quantity INTEGER NOT NULL CHECK (quantity > 0),
    FOREIGN KEY (variant_id, product_id) REFERENCES configuration_variant(id, product_id) ON DELETE RESTRICT
);
CREATE INDEX customer_order_line_order_idx ON customer_order_line(order_id);
CREATE INDEX customer_order_line_product_idx ON customer_order_line(product_id);

CREATE FUNCTION eval_configuration_node(p_expression JSONB, p_parameters JSONB, p_depth INTEGER)
RETURNS JSONB LANGUAGE plpgsql IMMUTABLE AS $$
DECLARE
    op TEXT;
    param_key TEXT;
    args JSONB;
    arg JSONB;
    a JSONB;
    b JSONB;
    c JSONB;
    d JSONB;
    n INTEGER;
    x NUMERIC;
    y NUMERIC;
    ratio NUMERIC;
BEGIN
    IF p_depth > 32 THEN
        RAISE EXCEPTION 'Слишком большая вложенность выражения';
    END IF;
    IF jsonb_typeof(p_expression) IS DISTINCT FROM 'object' THEN
        RAISE EXCEPTION 'Узел выражения должен быть объектом JSON';
    END IF;
    IF p_expression ? 'param' AND p_expression - 'param' = '{}'::JSONB THEN
        param_key := p_expression->>'param';
        IF jsonb_typeof(p_expression->'param') IS DISTINCT FROM 'string'
            OR (p_parameters ? param_key) IS NOT TRUE THEN
            RAISE EXCEPTION 'Неизвестный параметр: %', param_key;
        END IF;
        RETURN p_parameters->param_key;
    END IF;
    IF p_expression ? 'const' AND p_expression - 'const' = '{}'::JSONB THEN
        a := p_expression->'const';
        IF jsonb_typeof(a) = 'object' OR (jsonb_typeof(a) = 'array' AND EXISTS (
            SELECT FROM jsonb_array_elements(CASE WHEN jsonb_typeof(a) = 'array' THEN a ELSE '[]'::JSONB END) AS e(value)
            WHERE jsonb_typeof(value) IN ('object', 'array')
        )) THEN
            RAISE EXCEPTION 'Константа должна быть скалярным значением или списком скаляров';
        END IF;
        RETURN a;
    END IF;
    op := p_expression->>'op';
    args := p_expression->'args';
    IF jsonb_typeof(p_expression->'op') IS DISTINCT FROM 'string'
        OR jsonb_typeof(args) IS DISTINCT FROM 'array'
        OR p_expression - 'op' - 'args' <> '{}'::JSONB THEN
        RAISE EXCEPTION 'Укажите param, const или пару op и args';
    END IF;
    n := jsonb_array_length(args);
    IF NOT (CASE
        WHEN op IN ('and', 'or', 'min', 'max') THEN n >= 2
        WHEN op IN ('not', 'abs') THEN n = 1
        WHEN op IN ('eq', 'ne', 'gt', 'gte', 'lt', 'lte', 'in', 'add', 'sub', 'mul', 'div') THEN n = 2
        WHEN op = 'if' THEN n = 3
        WHEN op = 'ratio_in_range' THEN n = 4
        ELSE FALSE END) THEN
        RAISE EXCEPTION 'Неизвестный оператор или неверное число аргументов: % (%)', op, n;
    END IF;

    IF op IN ('and', 'or') THEN
        FOR arg IN SELECT e.item FROM jsonb_array_elements(args) AS e(item) LOOP
            a := eval_configuration_node(arg, p_parameters, p_depth + 1);
            IF jsonb_typeof(a) <> 'boolean' THEN
                RAISE EXCEPTION 'Для оператора % требуется логический аргумент', op;
            END IF;
            IF (op = 'and' AND a = 'false'::JSONB) OR (op = 'or' AND a = 'true'::JSONB) THEN
                RETURN a;
            END IF;
        END LOOP;
        RETURN to_jsonb(op = 'and');
    END IF;

    a := eval_configuration_node(args->0, p_parameters, p_depth + 1);
    IF op IN ('not', 'if') THEN
        IF jsonb_typeof(a) <> 'boolean' THEN
            RAISE EXCEPTION 'Для оператора % требуется логический аргумент', op;
        END IF;
        IF op = 'not' THEN RETURN to_jsonb(a = 'false'::JSONB); END IF;
        RETURN eval_configuration_node(args->(CASE WHEN a = 'true'::JSONB THEN 1 ELSE 2 END),
                                       p_parameters, p_depth + 1);
    END IF;
    IF n > 1 THEN b := eval_configuration_node(args->1, p_parameters, p_depth + 1); END IF;
    CASE op
        WHEN 'eq' THEN RETURN to_jsonb(a = b);
        WHEN 'ne' THEN RETURN to_jsonb(a <> b);
        WHEN 'in' THEN
            IF jsonb_typeof(b) <> 'array' THEN
                RAISE EXCEPTION 'Второй аргумент оператора in должен быть списком';
            END IF;
            RETURN to_jsonb(EXISTS (SELECT FROM jsonb_array_elements(b) AS e(value) WHERE value = a));
        ELSE NULL;
    END CASE;
    IF jsonb_typeof(a) <> 'number' OR (n > 1 AND jsonb_typeof(b) <> 'number') THEN
        RAISE EXCEPTION 'Для оператора % требуются числовые аргументы', op;
    END IF;
    x := a::NUMERIC;
    y := b::NUMERIC;
    CASE op
        WHEN 'gt' THEN RETURN to_jsonb(x > y);
        WHEN 'gte' THEN RETURN to_jsonb(x >= y);
        WHEN 'lt' THEN RETURN to_jsonb(x < y);
        WHEN 'lte' THEN RETURN to_jsonb(x <= y);
        WHEN 'add' THEN RETURN to_jsonb(x + y);
        WHEN 'sub' THEN RETURN to_jsonb(x - y);
        WHEN 'mul' THEN RETURN to_jsonb(x * y);
        WHEN 'abs' THEN RETURN to_jsonb(abs(x));
        WHEN 'div' THEN
            IF y = 0 THEN RAISE EXCEPTION 'Деление на ноль'; END IF;
            RETURN to_jsonb(x / y);
        WHEN 'ratio_in_range' THEN
            c := eval_configuration_node(args->2, p_parameters, p_depth + 1);
            d := eval_configuration_node(args->3, p_parameters, p_depth + 1);
            IF jsonb_typeof(c) <> 'number' OR jsonb_typeof(d) <> 'number' THEN
                RAISE EXCEPTION 'Границы отношения должны быть числами';
            END IF;
            IF y = 0 THEN RAISE EXCEPTION 'Деление на ноль'; END IF;
            ratio := x / y;
            RETURN to_jsonb(ratio BETWEEN c::NUMERIC AND d::NUMERIC);
        ELSE
            x := CASE WHEN op = 'min' THEN least(x, y) ELSE greatest(x, y) END;
            FOR arg IN SELECT value FROM jsonb_array_elements(args) WITH ORDINALITY AS e(value, pos) WHERE pos > 2 LOOP
                a := eval_configuration_node(arg, p_parameters, p_depth + 1);
                IF jsonb_typeof(a) <> 'number' THEN
                    RAISE EXCEPTION 'Для оператора % требуются числовые аргументы', op;
                END IF;
                x := CASE WHEN op = 'min' THEN least(x, a::NUMERIC) ELSE greatest(x, a::NUMERIC) END;
            END LOOP;
            RETURN to_jsonb(x);
    END CASE;
END;
$$;

CREATE FUNCTION eval_function(p_expression JSONB, p_parameters JSONB)
RETURNS JSONB LANGUAGE plpgsql IMMUTABLE AS $$
BEGIN
    IF jsonb_typeof(p_parameters) IS DISTINCT FROM 'object' THEN
        RAISE EXCEPTION 'Значения параметров должны быть объектом JSON';
    END IF;
    RETURN eval_configuration_node(p_expression, p_parameters, 1);
END;
$$;

CREATE FUNCTION check_configuration_template()
RETURNS TRIGGER LANGUAGE plpgsql AS $$
DECLARE
    spec JSONB;
    param_key TEXT;
    kind TEXT;
    used_keys TEXT[] := ARRAY[]::TEXT[];
BEGIN
    IF TG_OP = 'INSERT' THEN
        PERFORM 1 FROM product WHERE id = NEW.product_id FOR NO KEY UPDATE;
        IF NOT EXISTS (
            SELECT 1 FROM product p
            JOIN product_type pt ON pt.code = p.product_type_code
            WHERE p.id = NEW.product_id AND pt.can_have_bom
        ) THEN
            RAISE EXCEPTION 'Конфигуратор допустим только для изделий, у которых может быть состав (деталь, сборка, комплект, комплекс)';
        END IF;
        IF EXISTS (
            SELECT 1 FROM product p
            JOIN classifier_node cn ON cn.id = p.classifier_node_id
            WHERE p.id = NEW.product_id
              AND EXISTS (SELECT 1 FROM classifier_node child WHERE child.parent_id = cn.id)
        ) THEN
            RAISE EXCEPTION 'Конфигуратор создаётся только для терминального класса изделия';
        END IF;
        IF EXISTS (SELECT FROM customer_order_line WHERE product_id = NEW.product_id AND variant_id IS NULL) THEN
            RAISE EXCEPTION 'Нельзя включить конфигуратор для изделия, уже включённого в заказ без варианта';
        END IF;
    END IF;
    IF jsonb_typeof(NEW.parameters) IS DISTINCT FROM 'array' THEN
        RAISE EXCEPTION 'Состав параметров должен быть массивом JSON';
    END IF;
    FOR spec IN SELECT value FROM jsonb_array_elements(NEW.parameters) LOOP
        param_key := spec->>'key';
        kind := spec->>'type';
        IF jsonb_typeof(spec->'key') IS DISTINCT FROM 'string' OR btrim(param_key) = ''
            OR jsonb_typeof(spec->'label') IS DISTINCT FROM 'string' OR btrim(spec->>'label') = '' THEN
            RAISE EXCEPTION 'У каждого параметра должны быть строковый ключ и название';
        END IF;
        IF param_key = ANY(used_keys) THEN RAISE EXCEPTION 'Повторный ключ параметра: %', param_key; END IF;
        used_keys := array_append(used_keys, param_key);
        IF kind IS NULL OR kind NOT IN ('number', 'integer', 'text', 'enum', 'boolean') THEN
            RAISE EXCEPTION 'Неизвестный тип параметра «%»', param_key;
        END IF;
        IF (spec ? 'min' AND jsonb_typeof(spec->'min') <> 'number') OR
           (spec ? 'max' AND jsonb_typeof(spec->'max') <> 'number') OR
           (spec ?| ARRAY['min', 'max'] AND kind NOT IN ('number', 'integer')) THEN
            RAISE EXCEPTION 'Границы параметра «%» допустимы только для числового типа и должны быть числами', param_key;
        END IF;
        IF (spec->'min')::NUMERIC > (spec->'max')::NUMERIC THEN
            RAISE EXCEPTION 'Нижняя граница параметра «%» больше верхней', param_key;
        END IF;
        IF kind = 'enum' THEN
            IF jsonb_typeof(spec->'choices') IS DISTINCT FROM 'array' THEN
                RAISE EXCEPTION 'Для параметра «%» требуется список вариантов', param_key;
            END IF;
            IF jsonb_array_length(spec->'choices') = 0 OR EXISTS (
                SELECT FROM jsonb_array_elements(spec->'choices') AS e(value)
                WHERE jsonb_typeof(value) <> 'string' OR btrim(value #>> '{}') = ''
            ) THEN
                RAISE EXCEPTION 'Список вариантов параметра «%» должен содержать непустые строки', param_key;
            END IF;
        END IF;
    END LOOP;
    RETURN NEW;
END;
$$;

CREATE TRIGGER configuration_template_check
BEFORE INSERT OR UPDATE ON configuration_template
FOR EACH ROW EXECUTE FUNCTION check_configuration_template();

CREATE FUNCTION check_constraints(p_product_id INTEGER, p_parameters JSONB)
RETURNS BOOLEAN LANGUAGE plpgsql STABLE AS $$
DECLARE
    specs JSONB;
    spec JSONB;
    param_key TEXT;
    kind TEXT;
    val JSONB;
    rule RECORD;
    result JSONB;
BEGIN
    SELECT parameters INTO specs FROM configuration_template WHERE product_id = p_product_id;
    IF NOT FOUND THEN RAISE EXCEPTION 'Для изделия % не настроен конфигуратор', p_product_id; END IF;
    IF jsonb_typeof(p_parameters) IS DISTINCT FROM 'object' THEN
        RAISE EXCEPTION 'Значения параметров должны быть объектом JSON';
    END IF;
    IF EXISTS (SELECT FROM jsonb_object_keys(p_parameters) AS k(key)
               WHERE NOT EXISTS (SELECT FROM jsonb_array_elements(specs) AS s(value) WHERE value->>'key' = k.key)) THEN
        RAISE EXCEPTION 'Набор содержит параметры, которых нет в шаблоне';
    END IF;
    FOR spec IN SELECT value FROM jsonb_array_elements(specs) LOOP
        param_key := spec->>'key';
        kind := spec->>'type';
        val := p_parameters->param_key;
        IF val IS NULL OR val = 'null'::JSONB THEN RAISE EXCEPTION 'Укажите параметр «%»', param_key; END IF;
        IF (kind IN ('number', 'integer') AND jsonb_typeof(val) <> 'number') OR
           (kind IN ('text', 'enum') AND jsonb_typeof(val) <> 'string') OR
           (kind = 'boolean' AND jsonb_typeof(val) <> 'boolean') THEN
            RAISE EXCEPTION 'Неверный тип значения параметра «%»: ожидается %', param_key, kind;
        END IF;
        IF kind IN ('number', 'integer') THEN
            IF kind = 'integer' AND val::NUMERIC <> trunc(val::NUMERIC) THEN
                RAISE EXCEPTION 'Параметр «%» должен быть целым числом', param_key;
            END IF;
            IF val::NUMERIC < (spec->'min')::NUMERIC OR val::NUMERIC > (spec->'max')::NUMERIC THEN
                RAISE EXCEPTION 'Значение параметра «%» находится за пределами допустимого диапазона', param_key;
            END IF;
        ELSIF kind = 'enum' AND NOT (spec->'choices' @> jsonb_build_array(val)) THEN
            RAISE EXCEPTION 'Недопустимое значение перечисления «%»', param_key;
        END IF;
    END LOOP;
    FOR rule IN SELECT name, expression FROM configuration_rule WHERE product_id = p_product_id ORDER BY id LOOP
        BEGIN
            result := eval_function(rule.expression, p_parameters);
        EXCEPTION WHEN raise_exception OR data_exception THEN
            RAISE EXCEPTION 'Ошибка в ограничении «%»: %', rule.name, SQLERRM;
        END;
        IF jsonb_typeof(result) IS DISTINCT FROM 'boolean' THEN
            RAISE EXCEPTION 'Ограничение «%» должно возвращать логическое значение', rule.name;
        END IF;
        IF result = 'false'::JSONB THEN RAISE EXCEPTION 'Нарушено ограничение «%»', rule.name; END IF;
    END LOOP;
    RETURN TRUE;
END;
$$;

CREATE FUNCTION create_variant(p_product_id INTEGER, p_parameters JSONB)
RETURNS INTEGER LANGUAGE plpgsql AS $$
DECLARE
    variant INTEGER;
BEGIN
    -- Сериализуем создание вариантов одного шаблона; JSON может не поместиться в ключ B-tree.
    PERFORM 1 FROM configuration_template WHERE product_id = p_product_id FOR NO KEY UPDATE;
    PERFORM check_constraints(p_product_id, p_parameters);
    SELECT id INTO variant FROM configuration_variant
    WHERE product_id = p_product_id AND parameters = p_parameters ORDER BY id LIMIT 1;
    IF variant IS NULL THEN
        INSERT INTO configuration_variant(product_id, parameters) VALUES (p_product_id, p_parameters)
        RETURNING id INTO variant;
    END IF;
    RETURN variant;
END;
$$;

CREATE FUNCTION check_order_line_configuration()
RETURNS TRIGGER LANGUAGE plpgsql AS $$
BEGIN
    IF NEW.variant_id IS NULL THEN
        PERFORM 1 FROM product WHERE id = NEW.product_id FOR NO KEY UPDATE;
        IF EXISTS (SELECT FROM configuration_template WHERE product_id = NEW.product_id) THEN
            RAISE EXCEPTION 'Для типового изделия укажите вариант исполнения';
        END IF;
    END IF;
    RETURN NEW;
END;
$$;

CREATE TRIGGER customer_order_line_configuration_check
BEFORE INSERT OR UPDATE OF product_id, variant_id ON customer_order_line
FOR EACH ROW EXECUTE FUNCTION check_order_line_configuration();
-- CONFIGURATION_V10_END

-- ROUTE_V13_COST_BEGIN
CREATE OR REPLACE FUNCTION calc_cost(p_id_prod INTEGER, p_q DOUBLE PRECISION, p_route_no INTEGER)
RETURNS TABLE (
    material_cost NUMERIC,
    labor_cost NUMERIC,
    total_cost NUMERIC,
    unit_cost NUMERIC
) AS $$
    SELECT m.v, l.v, m.v + l.v, ROUND((m.v + l.v) / p_q::NUMERIC, 2)
    FROM (
             SELECT COALESCE(SUM(ROUND(i.qty * p.price, 2)), 0) AS v
             FROM (
                      SELECT t.product_id, t.unit_id, SUM(t.qty) AS qty
                      FROM production_route_items(p_id_prod, p_q::NUMERIC, p_route_no) t
                      WHERE NOT EXISTS (SELECT 1 FROM route_operation ro WHERE ro.route_id = t.route_id)
                        AND NOT EXISTS (SELECT 1 FROM bom_effective(t.product_id))
                      GROUP BY t.product_id, t.unit_id
                  ) i
             JOIN product p ON p.id = i.product_id
         ) m,
         (SELECT COALESCE(SUM(l.total_cost), 0) AS v FROM calc_labor(p_id_prod, p_q, p_route_no) l) l;
$$ LANGUAGE sql STABLE;

CREATE OR REPLACE FUNCTION calc_cost(p_id_prod INTEGER, p_q DOUBLE PRECISION DEFAULT 1)
RETURNS TABLE (material_cost NUMERIC, labor_cost NUMERIC, total_cost NUMERIC, unit_cost NUMERIC) AS $$
    SELECT * FROM calc_cost(p_id_prod, p_q, NULL);
$$ LANGUAGE sql STABLE;
-- ROUTE_V13_COST_END

-- CONFIGURATION_V14_FUNCTIONS_BEGIN
CREATE TABLE IF NOT EXISTS configuration_function (
    id SERIAL PRIMARY KEY,
    name TEXT NOT NULL CHECK (btrim(name) <> ''),
    arguments JSONB NOT NULL CHECK (jsonb_typeof(arguments) = 'array'),
    return_type TEXT NOT NULL CHECK (return_type IN ('boolean', 'number', 'text')),
    expression JSONB NOT NULL CHECK (jsonb_typeof(expression) = 'object')
);
CREATE UNIQUE INDEX IF NOT EXISTS configuration_function_name_ci_idx ON configuration_function(lower(name));

CREATE OR REPLACE FUNCTION eval_configuration_expression(
    p_expression JSONB, p_parameters JSONB, p_product_id INTEGER,
    p_formal_arguments JSONB, p_depth INTEGER
)
RETURNS JSONB LANGUAGE plpgsql STABLE AS $$
DECLARE
    op TEXT;
    args JSONB;
    arg JSONB;
    value JSONB;
    evaluated_args JSONB := '[]'::JSONB;
    actual_arguments JSONB := '{}'::JSONB;
    function_row RECORD;
    formal JSONB;
    actual JSONB;
    position INTEGER;
BEGIN
    IF p_depth > 32 THEN RAISE EXCEPTION 'Слишком большая вложенность выражения или функций'; END IF;
    IF jsonb_typeof(p_expression) IS DISTINCT FROM 'object' THEN
        RAISE EXCEPTION 'Узел выражения должен быть объектом JSON';
    END IF;
    IF p_expression ? 'arg' AND p_expression - 'arg' = '{}'::JSONB THEN
        IF jsonb_typeof(p_expression->'arg') IS DISTINCT FROM 'string'
           OR NOT (p_formal_arguments ? (p_expression->>'arg')) THEN
            RAISE EXCEPTION 'Неизвестный формальный аргумент: %', p_expression->>'arg';
        END IF;
        RETURN p_formal_arguments->(p_expression->>'arg');
    END IF;
    IF p_expression ? 'call' AND p_expression - 'call' - 'args' = '{}'::JSONB THEN
        IF jsonb_typeof(p_expression->'call') IS DISTINCT FROM 'number'
           OR jsonb_typeof(p_expression->'args') IS DISTINCT FROM 'array' THEN
            RAISE EXCEPTION 'Некорректный вызов функции';
        END IF;
        SELECT * INTO function_row FROM configuration_function
        WHERE id = (p_expression->>'call')::INTEGER;
        IF NOT FOUND THEN RAISE EXCEPTION 'Функция не найдена в библиотеке'; END IF;
        IF jsonb_array_length(p_expression->'args') <> jsonb_array_length(function_row.arguments) THEN
            RAISE EXCEPTION 'Неверное количество аргументов функции «%»', function_row.name;
        END IF;
        FOR formal, position IN
            SELECT e.argument, e.ordinal::INTEGER
            FROM jsonb_array_elements(function_row.arguments) WITH ORDINALITY AS e(argument, ordinal)
        LOOP
            actual := p_expression->'args'->(position - 1);
            value := eval_configuration_expression(actual, p_parameters, p_product_id, p_formal_arguments, p_depth + 1);
            CASE formal->>'type'
                WHEN 'number' THEN
                    IF jsonb_typeof(value) <> 'number' THEN RAISE EXCEPTION 'Аргумент «%» должен быть числом', formal->>'label'; END IF;
                WHEN 'integer' THEN
                    IF jsonb_typeof(value) <> 'number' OR value::NUMERIC <> trunc(value::NUMERIC) THEN
                        RAISE EXCEPTION 'Аргумент «%» должен быть целым числом', formal->>'label';
                    END IF;
                WHEN 'text' THEN
                    IF jsonb_typeof(value) <> 'string' THEN RAISE EXCEPTION 'Аргумент «%» должен быть текстом', formal->>'label'; END IF;
                WHEN 'boolean' THEN
                    IF jsonb_typeof(value) <> 'boolean' THEN RAISE EXCEPTION 'Аргумент «%» должен быть логическим', formal->>'label'; END IF;
                ELSE RAISE EXCEPTION 'Неизвестный тип формального аргумента';
            END CASE;
            actual_arguments := actual_arguments || jsonb_build_object(formal->>'key', value);
        END LOOP;
        RETURN eval_configuration_expression(
            function_row.expression, p_parameters, p_product_id, actual_arguments, p_depth + 1
        );
    END IF;
    IF p_expression ? 'param' OR p_expression ? 'const' THEN
        RETURN eval_configuration_node(p_expression, p_parameters, p_depth);
    END IF;
    op := p_expression->>'op';
    args := p_expression->'args';
    IF jsonb_typeof(p_expression->'op') IS DISTINCT FROM 'string'
       OR jsonb_typeof(args) IS DISTINCT FROM 'array'
       OR p_expression - 'op' - 'args' <> '{}'::JSONB THEN
        RAISE EXCEPTION 'Некорректный узел операции';
    END IF;
    IF op IN ('and', 'or') THEN
        IF jsonb_array_length(args) < 2 THEN RAISE EXCEPTION 'Операции И/ИЛИ требуют минимум два аргумента'; END IF;
        FOR arg IN SELECT e.item FROM jsonb_array_elements(args) AS e(item) LOOP
            value := eval_configuration_expression(arg, p_parameters, p_product_id, p_formal_arguments, p_depth + 1);
            IF jsonb_typeof(value) <> 'boolean' THEN RAISE EXCEPTION 'Для И/ИЛИ нужны логические аргументы'; END IF;
            IF (op = 'and' AND value = 'false'::JSONB) OR (op = 'or' AND value = 'true'::JSONB) THEN RETURN value; END IF;
        END LOOP;
        RETURN to_jsonb(op = 'and');
    END IF;
    IF op = 'if' THEN
        IF jsonb_array_length(args) <> 3 THEN RAISE EXCEPTION 'Операция если требует три аргумента'; END IF;
        value := eval_configuration_expression(args->0, p_parameters, p_product_id, p_formal_arguments, p_depth + 1);
        IF jsonb_typeof(value) <> 'boolean' THEN RAISE EXCEPTION 'Условие если должно быть логическим'; END IF;
        RETURN eval_configuration_expression(
            args->(CASE WHEN value = 'true'::JSONB THEN 1 ELSE 2 END),
            p_parameters, p_product_id, p_formal_arguments, p_depth + 1
        );
    END IF;
    FOR arg IN SELECT e.item FROM jsonb_array_elements(args) AS e(item) LOOP
        value := eval_configuration_expression(arg, p_parameters, p_product_id, p_formal_arguments, p_depth + 1);
        evaluated_args := evaluated_args || jsonb_build_array(jsonb_build_object('const', value));
    END LOOP;
    RETURN eval_configuration_node(jsonb_build_object('op', op, 'args', evaluated_args), p_parameters, p_depth);
END;
$$;

CREATE OR REPLACE FUNCTION check_constraints(p_product_id INTEGER, p_parameters JSONB)
RETURNS BOOLEAN LANGUAGE plpgsql STABLE AS $$
DECLARE
    specs JSONB;
    spec JSONB;
    param_key TEXT;
    kind TEXT;
    val JSONB;
    rule RECORD;
    result JSONB;
BEGIN
    SELECT parameters INTO specs FROM configuration_template WHERE product_id = p_product_id;
    IF NOT FOUND THEN RAISE EXCEPTION 'Для изделия % не настроен конфигуратор', p_product_id; END IF;
    IF jsonb_typeof(p_parameters) IS DISTINCT FROM 'object' THEN
        RAISE EXCEPTION 'Значения параметров должны быть объектом JSON';
    END IF;
    IF EXISTS (SELECT FROM jsonb_object_keys(p_parameters) AS k(key)
               WHERE NOT EXISTS (SELECT FROM jsonb_array_elements(specs) AS s(value) WHERE value->>'key' = k.key)) THEN
        RAISE EXCEPTION 'Набор содержит параметры, которых нет в шаблоне';
    END IF;
    FOR spec IN SELECT value FROM jsonb_array_elements(specs) LOOP
        param_key := spec->>'key';
        kind := spec->>'type';
        val := p_parameters->param_key;
        IF val IS NULL OR val = 'null'::JSONB THEN RAISE EXCEPTION 'Укажите параметр «%»', param_key; END IF;
        IF (kind IN ('number', 'integer') AND jsonb_typeof(val) <> 'number') OR
           (kind IN ('text', 'enum') AND jsonb_typeof(val) <> 'string') OR
           (kind = 'boolean' AND jsonb_typeof(val) <> 'boolean') THEN
            RAISE EXCEPTION 'Неверный тип значения параметра «%»: ожидается %', param_key, kind;
        END IF;
        IF kind IN ('number', 'integer') THEN
            IF kind = 'integer' AND val::NUMERIC <> trunc(val::NUMERIC) THEN
                RAISE EXCEPTION 'Параметр «%» должен быть целым числом', param_key;
            END IF;
            IF val::NUMERIC < (spec->'min')::NUMERIC OR val::NUMERIC > (spec->'max')::NUMERIC THEN
                RAISE EXCEPTION 'Значение параметра «%» находится за пределами допустимого диапазона', param_key;
            END IF;
        ELSIF kind = 'enum' AND NOT (spec->'choices' @> jsonb_build_array(val)) THEN
            RAISE EXCEPTION 'Недопустимое значение перечисления «%»', param_key;
        END IF;
    END LOOP;
    FOR rule IN SELECT name, expression FROM configuration_rule WHERE product_id = p_product_id ORDER BY id LOOP
        BEGIN
            result := eval_configuration_expression(rule.expression, p_parameters, p_product_id, '{}'::JSONB, 1);
        EXCEPTION WHEN raise_exception OR data_exception THEN
            RAISE EXCEPTION 'Ошибка в ограничении «%»: %', rule.name, SQLERRM;
        END;
        IF jsonb_typeof(result) IS DISTINCT FROM 'boolean' THEN
            RAISE EXCEPTION 'Ограничение «%» должно возвращать логическое значение', rule.name;
        END IF;
        IF result = 'false'::JSONB THEN RAISE EXCEPTION 'Нарушено ограничение «%»', rule.name; END IF;
    END LOOP;
    RETURN TRUE;
END;
$$;
-- CONFIGURATION_V14_FUNCTIONS_END

-- CONFIGURATION_V15_GLOBAL_FUNCTIONS_BEGIN
DO $$
DECLARE
    duplicate_function RECORD;
    candidate_name TEXT;
    suffix INTEGER;
BEGIN
    IF EXISTS (
        SELECT 1 FROM information_schema.columns
        WHERE table_schema = 'public' AND table_name = 'configuration_function'
          AND column_name = 'product_id'
    ) THEN
        FOR duplicate_function IN
            SELECT current_function.id, current_function.name, current_function.product_id
            FROM configuration_function AS current_function
            WHERE EXISTS (
                SELECT 1 FROM configuration_function AS earlier_function
                WHERE lower(earlier_function.name) = lower(current_function.name)
                  AND earlier_function.id < current_function.id
            )
            ORDER BY current_function.id
        LOOP
            candidate_name := duplicate_function.name || ' [изделие ' || duplicate_function.product_id || ']';
            suffix := 2;
            WHILE EXISTS (
                SELECT 1 FROM configuration_function
                WHERE lower(name) = lower(candidate_name) AND id <> duplicate_function.id
            ) LOOP
                candidate_name := duplicate_function.name || ' [изделие ' ||
                    duplicate_function.product_id || ', ' || suffix || ']';
                suffix := suffix + 1;
            END LOOP;
            UPDATE configuration_function SET name = candidate_name WHERE id = duplicate_function.id;
        END LOOP;

        ALTER TABLE configuration_function
            DROP CONSTRAINT IF EXISTS configuration_function_product_id_name_key;
        ALTER TABLE configuration_function
            DROP CONSTRAINT IF EXISTS configuration_function_product_id_fkey;
        DROP INDEX IF EXISTS configuration_function_product_idx;
        ALTER TABLE configuration_function DROP COLUMN product_id;
    END IF;

    CREATE UNIQUE INDEX IF NOT EXISTS configuration_function_name_ci_idx
        ON configuration_function(lower(name));
END;
$$;

CREATE OR REPLACE FUNCTION eval_configuration_expression(
    p_expression JSONB, p_parameters JSONB, p_product_id INTEGER,
    p_formal_arguments JSONB, p_depth INTEGER
)
RETURNS JSONB LANGUAGE plpgsql STABLE AS $$
DECLARE
    op TEXT;
    args JSONB;
    arg JSONB;
    value JSONB;
    evaluated_args JSONB := '[]'::JSONB;
    actual_arguments JSONB := '{}'::JSONB;
    function_row RECORD;
    formal JSONB;
    actual JSONB;
    position INTEGER;
BEGIN
    IF p_depth > 32 THEN RAISE EXCEPTION 'Слишком большая вложенность выражения или функций'; END IF;
    IF jsonb_typeof(p_expression) IS DISTINCT FROM 'object' THEN
        RAISE EXCEPTION 'Узел выражения должен быть объектом JSON';
    END IF;
    IF p_expression ? 'arg' AND p_expression - 'arg' = '{}'::JSONB THEN
        IF jsonb_typeof(p_expression->'arg') IS DISTINCT FROM 'string'
           OR NOT (p_formal_arguments ? (p_expression->>'arg')) THEN
            RAISE EXCEPTION 'Неизвестный формальный аргумент: %', p_expression->>'arg';
        END IF;
        RETURN p_formal_arguments->(p_expression->>'arg');
    END IF;
    IF p_expression ? 'call' AND p_expression - 'call' - 'args' = '{}'::JSONB THEN
        IF jsonb_typeof(p_expression->'call') IS DISTINCT FROM 'number'
           OR jsonb_typeof(p_expression->'args') IS DISTINCT FROM 'array' THEN
            RAISE EXCEPTION 'Некорректный вызов функции';
        END IF;
        SELECT * INTO function_row FROM configuration_function
        WHERE id = (p_expression->>'call')::INTEGER;
        IF NOT FOUND THEN RAISE EXCEPTION 'Функция не найдена в библиотеке'; END IF;
        IF jsonb_array_length(p_expression->'args') <> jsonb_array_length(function_row.arguments) THEN
            RAISE EXCEPTION 'Неверное количество аргументов функции «%»', function_row.name;
        END IF;
        FOR formal, position IN
            SELECT e.argument, e.ordinal::INTEGER
            FROM jsonb_array_elements(function_row.arguments) WITH ORDINALITY AS e(argument, ordinal)
        LOOP
            actual := p_expression->'args'->(position - 1);
            value := eval_configuration_expression(actual, p_parameters, p_product_id, p_formal_arguments, p_depth + 1);
            CASE formal->>'type'
                WHEN 'number' THEN
                    IF jsonb_typeof(value) <> 'number' THEN RAISE EXCEPTION 'Аргумент «%» должен быть числом', formal->>'label'; END IF;
                WHEN 'integer' THEN
                    IF jsonb_typeof(value) <> 'number' OR value::NUMERIC <> trunc(value::NUMERIC) THEN
                        RAISE EXCEPTION 'Аргумент «%» должен быть целым числом', formal->>'label';
                    END IF;
                WHEN 'text' THEN
                    IF jsonb_typeof(value) <> 'string' THEN RAISE EXCEPTION 'Аргумент «%» должен быть текстом', formal->>'label'; END IF;
                WHEN 'boolean' THEN
                    IF jsonb_typeof(value) <> 'boolean' THEN RAISE EXCEPTION 'Аргумент «%» должен быть логическим', formal->>'label'; END IF;
                ELSE RAISE EXCEPTION 'Неизвестный тип формального аргумента';
            END CASE;
            actual_arguments := actual_arguments || jsonb_build_object(formal->>'key', value);
        END LOOP;
        RETURN eval_configuration_expression(
            function_row.expression, p_parameters, p_product_id, actual_arguments, p_depth + 1
        );
    END IF;
    IF p_expression ? 'param' OR p_expression ? 'const' THEN
        RETURN eval_configuration_node(p_expression, p_parameters, p_depth);
    END IF;
    op := p_expression->>'op';
    args := p_expression->'args';
    IF jsonb_typeof(p_expression->'op') IS DISTINCT FROM 'string'
       OR jsonb_typeof(args) IS DISTINCT FROM 'array'
       OR p_expression - 'op' - 'args' <> '{}'::JSONB THEN
        RAISE EXCEPTION 'Некорректный узел операции';
    END IF;
    IF op IN ('and', 'or') THEN
        IF jsonb_array_length(args) < 2 THEN RAISE EXCEPTION 'Операции И/ИЛИ требуют минимум два аргумента'; END IF;
        FOR arg IN SELECT e.item FROM jsonb_array_elements(args) AS e(item) LOOP
            value := eval_configuration_expression(arg, p_parameters, p_product_id, p_formal_arguments, p_depth + 1);
            IF jsonb_typeof(value) <> 'boolean' THEN RAISE EXCEPTION 'Для И/ИЛИ нужны логические аргументы'; END IF;
            IF (op = 'and' AND value = 'false'::JSONB) OR (op = 'or' AND value = 'true'::JSONB) THEN RETURN value; END IF;
        END LOOP;
        RETURN to_jsonb(op = 'and');
    END IF;
    IF op = 'if' THEN
        IF jsonb_array_length(args) <> 3 THEN RAISE EXCEPTION 'Операция если требует три аргумента'; END IF;
        value := eval_configuration_expression(args->0, p_parameters, p_product_id, p_formal_arguments, p_depth + 1);
        IF jsonb_typeof(value) <> 'boolean' THEN RAISE EXCEPTION 'Условие если должно быть логическим'; END IF;
        RETURN eval_configuration_expression(
            args->(CASE WHEN value = 'true'::JSONB THEN 1 ELSE 2 END),
            p_parameters, p_product_id, p_formal_arguments, p_depth + 1
        );
    END IF;
    FOR arg IN SELECT e.item FROM jsonb_array_elements(args) AS e(item) LOOP
        value := eval_configuration_expression(arg, p_parameters, p_product_id, p_formal_arguments, p_depth + 1);
        evaluated_args := evaluated_args || jsonb_build_array(jsonb_build_object('const', value));
    END LOOP;
    RETURN eval_configuration_node(jsonb_build_object('op', op, 'args', evaluated_args), p_parameters, p_depth);
END;
$$;
-- CONFIGURATION_V15_GLOBAL_FUNCTIONS_END

-- CONFIGURATION_V16_BEGIN
-- Задание 8: конструктор изделий из библиотеки компонентов.
-- Переопределение параметров в дочерних классах, обязательность и группы параметров,
-- слоты компонентов в шаблоне, кросс-компонентные правила, детальный отчёт о нарушениях,
-- спецификация и ведомость материалов варианта, правила по умолчанию.

-- =====================================================
-- 16.1. Метаданные параметров и переопределение в потомках
-- =====================================================
ALTER TABLE parameter_definition
    ADD COLUMN IF NOT EXISTS is_required BOOLEAN NOT NULL DEFAULT FALSE,
    ADD COLUMN IF NOT EXISTS param_group TEXT,
    ADD COLUMN IF NOT EXISTS overrides_id INTEGER
        CONSTRAINT parameter_definition_overrides_fkey REFERENCES parameter_definition(id) ON DELETE RESTRICT;

-- Класс p_node входит в поддерево класса p_root (включая сам p_root)
CREATE OR REPLACE FUNCTION class_in_subtree(p_node INTEGER, p_root INTEGER)
RETURNS BOOLEAN LANGUAGE sql STABLE AS $$
    WITH RECURSIVE ancestors AS (
        SELECT id, parent_id FROM classifier_node WHERE id = p_node
        UNION ALL
        SELECT cn.id, cn.parent_id FROM classifier_node cn JOIN ancestors a ON cn.id = a.parent_id
    )
    SELECT EXISTS (SELECT 1 FROM ancestors WHERE id = p_root);
$$;

-- Действующие параметры класса: ближайшее определение по имени побеждает (переопределение потомка)
CREATE OR REPLACE VIEW v_effective_class_parameters AS
WITH RECURSIVE node_ancestors AS (
    SELECT id AS node_id, id AS ancestor_id, 0 AS depth FROM classifier_node
    UNION ALL
    SELECT na.node_id, cn.parent_id, na.depth + 1
    FROM node_ancestors na JOIN classifier_node cn ON cn.id = na.ancestor_id
    WHERE cn.parent_id IS NOT NULL
)
SELECT DISTINCT ON (na.node_id, pd.name)
    na.node_id AS classifier_node_id,
    pd.id AS parameter_definition_id,
    pd.name,
    pd.unit_id,
    pd.value_type,
    pd.sort_order,
    pd.is_required,
    pd.param_group,
    pd.overrides_id,
    na.ancestor_id AS defined_at_node_id,
    na.depth
FROM node_ancestors na
JOIN parameter_definition pd ON pd.classifier_node_id = na.ancestor_id
ORDER BY na.node_id, pd.name, na.depth;

-- Допустимый числовой диапазон с учётом цепочки переопределений (ближайший заданный)
CREATE OR REPLACE FUNCTION effective_numeric_range(p_def INTEGER, OUT min_value NUMERIC, OUT max_value NUMERIC)
LANGUAGE sql STABLE AS $$
    WITH RECURSIVE chain AS (
        SELECT id, overrides_id, 0 AS depth FROM parameter_definition WHERE id = p_def
        UNION ALL
        SELECT pd.id, pd.overrides_id, c.depth + 1
        FROM parameter_definition pd JOIN chain c ON pd.id = c.overrides_id
    )
    SELECT c.min_value, c.max_value
    FROM chain ch JOIN parameter_numeric_constraint c ON c.parameter_definition_id = ch.id
    ORDER BY ch.depth LIMIT 1;
$$;

-- Ограничение набора значений перечисления (в т.ч. сужение при переопределении)
CREATE TABLE IF NOT EXISTS parameter_enum_allowed (
    parameter_definition_id INTEGER NOT NULL REFERENCES parameter_definition(id) ON DELETE CASCADE,
    enum_value_id           INTEGER NOT NULL REFERENCES enum_value(id) ON DELETE CASCADE,
    PRIMARY KEY (parameter_definition_id, enum_value_id)
);

-- Базовое определение параметра (корень цепочки переопределений): правила ссылаются на него
CREATE OR REPLACE FUNCTION parameter_root_id(p_def INTEGER)
RETURNS INTEGER LANGUAGE sql STABLE AS $$
    WITH RECURSIVE chain AS (
        SELECT id, overrides_id FROM parameter_definition WHERE id = p_def
        UNION ALL
        SELECT pd.id, pd.overrides_id FROM parameter_definition pd JOIN chain c ON pd.id = c.overrides_id
    )
    SELECT id FROM chain WHERE overrides_id IS NULL LIMIT 1;
$$;

-- Допустимые значения перечисления с учётом цепочки переопределений (ближайший заданный набор)
CREATE OR REPLACE FUNCTION effective_enum_allowed(p_def INTEGER)
RETURNS INTEGER[] LANGUAGE sql STABLE AS $$
    WITH RECURSIVE chain AS (
        SELECT id, overrides_id, 0 AS depth FROM parameter_definition WHERE id = p_def
        UNION ALL
        SELECT pd.id, pd.overrides_id, c.depth + 1
        FROM parameter_definition pd JOIN chain c ON pd.id = c.overrides_id
    ), ranked AS (
        SELECT ch.depth, a.enum_value_id
        FROM chain ch JOIN parameter_enum_allowed a ON a.parameter_definition_id = ch.id
    )
    SELECT COALESCE(array_agg(enum_value_id) FILTER (WHERE depth = (SELECT MIN(depth) FROM ranked)), ARRAY[]::INTEGER[])
    FROM ranked;
$$;

-- Переопределение разрешено только для параметра строго родительского класса с тем же именем, типом и ЕИ
CREATE OR REPLACE FUNCTION prevent_duplicate_inherited_param()
RETURNS TRIGGER AS $$
DECLARE
    v_target RECORD;
BEGIN
    IF EXISTS (SELECT 1 FROM parameter_definition WHERE overrides_id = NEW.id
               AND (name <> NEW.name OR value_type <> NEW.value_type OR unit_id IS DISTINCT FROM NEW.unit_id)) THEN
        RAISE EXCEPTION 'Нельзя изменить имя, тип или ЕИ параметра: есть переопределения в дочерних классах';
    END IF;
    IF NEW.overrides_id IS NOT NULL THEN
        IF NEW.overrides_id = NEW.id THEN
            RAISE EXCEPTION 'Параметр не может переопределять сам себя';
        END IF;
        SELECT * INTO v_target FROM parameter_definition WHERE id = NEW.overrides_id;
        IF NOT FOUND THEN
            RAISE EXCEPTION 'Переопределяемый параметр не найден';
        END IF;
        IF v_target.name <> NEW.name OR v_target.value_type <> NEW.value_type
           OR v_target.unit_id IS DISTINCT FROM NEW.unit_id THEN
            RAISE EXCEPTION 'Переопределение должно сохранять имя, тип и единицу измерения параметра';
        END IF;
        IF v_target.classifier_node_id = NEW.classifier_node_id
           OR NOT class_in_subtree(NEW.classifier_node_id, v_target.classifier_node_id) THEN
            RAISE EXCEPTION 'Переопределять можно только параметр родительского класса';
        END IF;
    ELSIF EXISTS (
        SELECT 1 FROM v_inherited_parameters
        WHERE classifier_node_id = NEW.classifier_node_id
          AND name = NEW.name
          AND parameter_definition_id != NEW.id
          AND defined_at_node_id != NEW.classifier_node_id
    ) THEN
        RAISE EXCEPTION 'Параметр с именем "%" уже существует для этого узла или унаследован от родителя', NEW.name;
    END IF;
    RETURN NEW;
END;
$$ LANGUAGE plpgsql;

-- Значение проверяется по действующему диапазону (с учётом унаследованных ограничений)
CREATE OR REPLACE FUNCTION check_numeric_constraint()
RETURNS TRIGGER AS $$
DECLARE
    v_min NUMERIC;
    v_max NUMERIC;
    v_val NUMERIC;
BEGIN
    IF NEW.value_int IS NULL AND NEW.value_real IS NULL THEN
        RETURN NEW;
    END IF;
    SELECT * INTO v_min, v_max FROM effective_numeric_range(NEW.parameter_definition_id);
    IF v_min IS NOT NULL THEN
        v_val := COALESCE(NEW.value_int, NEW.value_real);
        IF v_val < v_min OR v_val > v_max THEN
            RAISE EXCEPTION 'Значение параметра % должно быть в диапазоне [%, %]',
                            NEW.parameter_definition_id, v_min, v_max;
        END IF;
    END IF;
    RETURN NEW;
END;
$$ LANGUAGE plpgsql;

-- Диапазон переопределения не может выходить за родительский
CREATE OR REPLACE FUNCTION check_numeric_constraint_narrowing()
RETURNS TRIGGER LANGUAGE plpgsql AS $$
DECLARE
    v_over INTEGER;
    p_min NUMERIC;
    p_max NUMERIC;
BEGIN
    SELECT overrides_id INTO v_over FROM parameter_definition WHERE id = NEW.parameter_definition_id;
    IF v_over IS NOT NULL THEN
        SELECT * INTO p_min, p_max FROM effective_numeric_range(v_over);
        IF p_min IS NOT NULL AND (NEW.min_value < p_min OR NEW.max_value > p_max) THEN
            RAISE EXCEPTION 'Диапазон переопределения должен быть внутри родительского [%..%]', p_min, p_max;
        END IF;
    END IF;
    RETURN NEW;
END;
$$;

CREATE OR REPLACE TRIGGER trg_check_numeric_constraint_narrowing
BEFORE INSERT OR UPDATE ON parameter_numeric_constraint
FOR EACH ROW EXECUTE FUNCTION check_numeric_constraint_narrowing();

CREATE OR REPLACE FUNCTION check_enum_allowed_subset()
RETURNS TRIGGER LANGUAGE plpgsql AS $$
DECLARE
    v_over INTEGER;
    v_type TEXT;
    v_allowed INTEGER[];
BEGIN
    SELECT value_type, overrides_id INTO v_type, v_over FROM parameter_definition WHERE id = NEW.parameter_definition_id;
    IF v_type <> 'enum' THEN
        RAISE EXCEPTION 'Набор допустимых значений задаётся только для перечислений';
    END IF;
    IF v_over IS NOT NULL THEN
        v_allowed := effective_enum_allowed(v_over);
        IF v_allowed <> ARRAY[]::INTEGER[] AND NOT NEW.enum_value_id = ANY(v_allowed) THEN
            RAISE EXCEPTION 'Переопределение может только сужать набор допустимых значений перечисления';
        END IF;
    END IF;
    RETURN NEW;
END;
$$;

CREATE OR REPLACE TRIGGER trg_check_enum_allowed_subset
BEFORE INSERT OR UPDATE ON parameter_enum_allowed
FOR EACH ROW EXECUTE FUNCTION check_enum_allowed_subset();

-- При изменении родительского диапазона перепроверяем все дочерние переопределения (только сужение)
CREATE OR REPLACE FUNCTION revalidate_numeric_overrides()
RETURNS TRIGGER LANGUAGE plpgsql AS $$
DECLARE
    affected INTEGER := COALESCE(NEW.parameter_definition_id, OLD.parameter_definition_id);
    p_min NUMERIC;
    p_max NUMERIC;
    child_id INTEGER;
    c_min NUMERIC;
    c_max NUMERIC;
BEGIN
    SELECT * INTO p_min, p_max FROM effective_numeric_range(affected);
    IF p_min IS NULL THEN RETURN NULL; END IF;
    FOR child_id IN
        WITH RECURSIVE descendants AS (
            SELECT id FROM parameter_definition WHERE overrides_id = affected
            UNION ALL
            SELECT pd.id FROM parameter_definition pd JOIN descendants d ON pd.overrides_id = d.id
        )
        SELECT id FROM descendants
    LOOP
        SELECT min_value, max_value INTO c_min, c_max FROM parameter_numeric_constraint WHERE parameter_definition_id = child_id;
        IF c_min IS NOT NULL AND (c_min < p_min OR c_max > p_max) THEN
            RAISE EXCEPTION 'Диапазон переопределения (параметр %) должен быть внутри родительского [%..%]', child_id, p_min, p_max;
        END IF;
    END LOOP;
    RETURN NULL;
END;
$$;

CREATE OR REPLACE TRIGGER trg_revalidate_numeric_overrides
AFTER INSERT OR UPDATE OR DELETE ON parameter_numeric_constraint
FOR EACH ROW EXECUTE FUNCTION revalidate_numeric_overrides();

-- При сужении родительского набора перечисления перепроверяем дочерние наборы
CREATE OR REPLACE FUNCTION revalidate_enum_overrides()
RETURNS TRIGGER LANGUAGE plpgsql AS $$
DECLARE
    affected INTEGER := COALESCE(NEW.parameter_definition_id, OLD.parameter_definition_id);
    p_allowed INTEGER[];
    child_id INTEGER;
    c_allowed INTEGER[];
BEGIN
    p_allowed := effective_enum_allowed(affected);
    IF p_allowed = ARRAY[]::INTEGER[] THEN RETURN NULL; END IF;
    FOR child_id IN
        WITH RECURSIVE descendants AS (
            SELECT id FROM parameter_definition WHERE overrides_id = affected
            UNION ALL
            SELECT pd.id FROM parameter_definition pd JOIN descendants d ON pd.overrides_id = d.id
        )
        SELECT id FROM descendants
    LOOP
        SELECT COALESCE(array_agg(enum_value_id), ARRAY[]::INTEGER[]) INTO c_allowed
        FROM parameter_enum_allowed WHERE parameter_definition_id = child_id;
        IF c_allowed <> ARRAY[]::INTEGER[] AND NOT c_allowed <@ p_allowed THEN
            RAISE EXCEPTION 'Набор переопределения (параметр %) должен быть подмножеством родительского', child_id;
        END IF;
    END LOOP;
    RETURN NULL;
END;
$$;

CREATE OR REPLACE TRIGGER trg_revalidate_enum_overrides
AFTER INSERT OR UPDATE OR DELETE ON parameter_enum_allowed
FOR EACH ROW EXECUTE FUNCTION revalidate_enum_overrides();

CREATE OR REPLACE FUNCTION check_parameter_allowed_value()
RETURNS TRIGGER LANGUAGE plpgsql AS $$
DECLARE
    v_allowed INTEGER[];
BEGIN
    IF NEW.value_enum_id IS NOT NULL THEN
        v_allowed := effective_enum_allowed(NEW.parameter_definition_id);
        IF v_allowed <> ARRAY[]::INTEGER[] AND NOT NEW.value_enum_id = ANY(v_allowed) THEN
            RAISE EXCEPTION 'Недопустимое значение перечисления для параметра %', NEW.parameter_definition_id;
        END IF;
    END IF;
    RETURN NEW;
END;
$$;

CREATE OR REPLACE TRIGGER trg_check_parameter_allowed_value
BEFORE INSERT OR UPDATE ON product_parameter_value
FOR EACH ROW EXECUTE FUNCTION check_parameter_allowed_value();

-- Значение хранится под действующим определением параметра класса изделия
CREATE OR REPLACE FUNCTION check_parameter_belongs_to_product_class()
RETURNS TRIGGER AS $$
DECLARE
    v_product_node_id INTEGER;
    v_param_name TEXT;
    v_effective INTEGER;
BEGIN
    SELECT classifier_node_id INTO v_product_node_id FROM product WHERE id = NEW.product_id;
    SELECT name INTO v_param_name FROM parameter_definition WHERE id = NEW.parameter_definition_id;
    SELECT parameter_definition_id INTO v_effective
    FROM v_effective_class_parameters
    WHERE classifier_node_id = v_product_node_id AND name = v_param_name;
    IF v_effective IS NULL THEN
        RAISE EXCEPTION 'Параметр (node_id=%) не принадлежит классу продукта (node_id=%)',
                        NEW.parameter_definition_id, v_product_node_id;
    END IF;
    IF v_effective <> NEW.parameter_definition_id THEN
        RAISE EXCEPTION 'Параметр «%» переопределён в классе изделия: используйте параметр id=%', v_param_name, v_effective;
    END IF;
    RETURN NEW;
END;
$$ LANGUAGE plpgsql;

-- =====================================================
-- 16.2. Шаблон как скелетная спецификация: слоты компонентов
-- =====================================================
CREATE TABLE IF NOT EXISTS configuration_slot (
    id                 SERIAL PRIMARY KEY,
    product_id         INTEGER NOT NULL REFERENCES configuration_template(product_id) ON DELETE CASCADE,
    key                TEXT NOT NULL CHECK (key ~ '^[A-Za-z_][A-Za-z0-9_]*$'),
    label              TEXT NOT NULL CHECK (btrim(label) <> ''),
    classifier_node_id INTEGER NOT NULL REFERENCES classifier_node(id) ON DELETE RESTRICT,
    is_required        BOOLEAN NOT NULL DEFAULT TRUE,
    quantity           NUMERIC(18,6) NOT NULL DEFAULT 1 CHECK (quantity > 0),
    position_no        INTEGER NOT NULL DEFAULT 0,
    UNIQUE (product_id, key)
);

CREATE TABLE IF NOT EXISTS configuration_variant_component (
    id           SERIAL PRIMARY KEY,
    variant_id   INTEGER NOT NULL REFERENCES configuration_variant(id) ON DELETE CASCADE,
    slot_id      INTEGER NOT NULL REFERENCES configuration_slot(id) ON DELETE RESTRICT,
    component_id INTEGER NOT NULL REFERENCES product(id) ON DELETE RESTRICT,
    UNIQUE (variant_id, slot_id)
);
CREATE INDEX IF NOT EXISTS configuration_variant_component_variant_idx ON configuration_variant_component(variant_id);

-- Обязательные параметры класса компонента, которые не заполнены
CREATE OR REPLACE FUNCTION component_missing_required_params(p_product_id INTEGER)
RETURNS TEXT[] LANGUAGE sql STABLE AS $$
    SELECT COALESCE(array_agg(ep.name ORDER BY ep.sort_order, ep.parameter_definition_id), ARRAY[]::TEXT[])
    FROM v_effective_class_parameters ep
    JOIN product p ON p.id = p_product_id AND p.classifier_node_id = ep.classifier_node_id
    WHERE ep.is_required
      AND NOT EXISTS (SELECT 1 FROM product_parameter_value v
                      WHERE v.product_id = p_product_id AND v.parameter_definition_id = ep.parameter_definition_id);
$$;

CREATE OR REPLACE FUNCTION check_variant_component()
RETURNS TRIGGER LANGUAGE plpgsql AS $$
DECLARE
    v_template_product INTEGER;
    v_slot RECORD;
    v_product RECORD;
    v_missing TEXT[];
BEGIN
    SELECT product_id INTO v_template_product FROM configuration_variant WHERE id = NEW.variant_id;
    SELECT * INTO v_slot FROM configuration_slot WHERE id = NEW.slot_id;
    IF v_slot.product_id IS DISTINCT FROM v_template_product THEN
        RAISE EXCEPTION 'Позиция не принадлежит шаблону варианта исполнения';
    END IF;
    SELECT * INTO v_product FROM product WHERE id = NEW.component_id;
    IF v_product.id = v_template_product THEN
        RAISE EXCEPTION 'Изделие не может быть компонентом самого себя';
    END IF;
    IF NOT class_in_subtree(v_product.classifier_node_id, v_slot.classifier_node_id) THEN
        RAISE EXCEPTION 'Компонент «%» не относится к классу позиции «%»', v_product.name, v_slot.label;
    END IF;
    v_missing := component_missing_required_params(NEW.component_id);
    IF v_missing <> ARRAY[]::TEXT[] THEN
        RAISE EXCEPTION 'У компонента «%» не заполнены обязательные параметры: %', v_product.name, array_to_string(v_missing, ', ');
    END IF;
    RETURN NEW;
END;
$$;

CREATE OR REPLACE TRIGGER configuration_variant_component_check
BEFORE INSERT OR UPDATE ON configuration_variant_component
FOR EACH ROW EXECUTE FUNCTION check_variant_component();

-- =====================================================
-- 16.3. Кросс-компонентные выражения и контекст конфигурации
-- =====================================================
-- Контекст: для каждой выбранной позиции — компонент, его вес (кг) и значения параметров класса
CREATE OR REPLACE FUNCTION configuration_context(p_product_id INTEGER, p_components JSONB)
RETURNS JSONB LANGUAGE plpgsql STABLE AS $$
DECLARE
    slot RECORD;
    prod RECORD;
    ep RECORD;
    v RECORD;
    context JSONB := '{}'::JSONB;
    params JSONB;
    names JSONB;
    value JSONB;
    pid INTEGER;
    root_id INTEGER;
BEGIN
    FOR slot IN SELECT * FROM configuration_slot WHERE product_id = p_product_id ORDER BY position_no, id LOOP
        IF NOT (p_components ? slot.key) THEN CONTINUE; END IF;
        pid := (p_components->>slot.key)::INTEGER;
        SELECT * INTO prod FROM product WHERE id = pid;
        IF NOT FOUND THEN CONTINUE; END IF;
        params := '{}'::JSONB;
        names := '{}'::JSONB;
        FOR ep IN SELECT * FROM v_effective_class_parameters WHERE classifier_node_id = prod.classifier_node_id LOOP
            SELECT * INTO v FROM product_parameter_value
            WHERE product_id = pid AND parameter_definition_id = ep.parameter_definition_id;
            IF NOT FOUND THEN CONTINUE; END IF;
            value := CASE ep.value_type
                WHEN 'str' THEN to_jsonb(v.value_str)
                WHEN 'int' THEN to_jsonb(v.value_int)
                WHEN 'real' THEN to_jsonb(v.value_real)
                WHEN 'enum' THEN (SELECT to_jsonb(COALESCE(ev.value_str, ev.value_int::TEXT, ev.value_real::TEXT))
                                  FROM enum_value ev WHERE ev.id = v.value_enum_id)
            END;
            root_id := parameter_root_id(ep.parameter_definition_id);
            params := params || jsonb_build_object(root_id::TEXT, value);
            names := names || jsonb_build_object(root_id::TEXT, ep.name);
        END LOOP;
        context := context || jsonb_build_object(slot.key, jsonb_build_object(
            'label', slot.label,
            'component_id', pid,
            'component_name', prod.name,
            'weight_kg', prod.weight_gram / 1000.0,
            'quantity', slot.quantity,
            'params', params,
            'param_names', names));
    END LOOP;
    RETURN context;
END;
$$;

-- Ключи позиций, упомянутые в выражении (для отчёта о конфликтующих компонентах)
CREATE OR REPLACE FUNCTION configuration_expression_slots(p_expression JSONB)
RETURNS TEXT[] LANGUAGE plpgsql IMMUTABLE AS $$
DECLARE
    result TEXT[] := ARRAY[]::TEXT[];
    item JSONB;
BEGIN
    IF jsonb_typeof(p_expression) = 'object' THEN
        IF p_expression ? 'slot_param' AND jsonb_typeof(p_expression->'slot_param') = 'object' THEN
            result := array_append(result, p_expression->'slot_param'->>'slot');
        END IF;
        FOR item IN SELECT value FROM jsonb_each(p_expression) LOOP
            result := result || configuration_expression_slots(item);
        END LOOP;
    ELSIF jsonb_typeof(p_expression) = 'array' THEN
        FOR item IN SELECT value FROM jsonb_array_elements(p_expression) LOOP
            result := result || configuration_expression_slots(item);
        END LOOP;
    END IF;
    RETURN result;
END;
$$;

-- Вычислитель с контекстом компонентов: узлы {"slot_param":{"slot","param_id"}} и {"total_weight":{}}
CREATE OR REPLACE FUNCTION eval_configuration_expression(
    p_expression JSONB, p_parameters JSONB, p_product_id INTEGER,
    p_formal_arguments JSONB, p_depth INTEGER, p_context JSONB
)
RETURNS JSONB LANGUAGE plpgsql STABLE AS $$
DECLARE
    op TEXT;
    args JSONB;
    arg JSONB;
    value JSONB;
    evaluated_args JSONB := '[]'::JSONB;
    actual_arguments JSONB := '{}'::JSONB;
    function_row RECORD;
    formal JSONB;
    actual JSONB;
    position INTEGER;
    slot_key TEXT;
    param_key TEXT;
    entry JSONB;
    total NUMERIC;
BEGIN
    IF p_depth > 32 THEN RAISE EXCEPTION 'Слишком большая вложенность выражения или функций'; END IF;
    IF jsonb_typeof(p_expression) IS DISTINCT FROM 'object' THEN
        RAISE EXCEPTION 'Узел выражения должен быть объектом JSON';
    END IF;
    IF p_expression ? 'slot_param' AND p_expression - 'slot_param' = '{}'::JSONB THEN
        IF jsonb_typeof(p_expression->'slot_param') IS DISTINCT FROM 'object'
           OR jsonb_typeof(p_expression->'slot_param'->'slot') IS DISTINCT FROM 'string'
           OR jsonb_typeof(p_expression->'slot_param'->'param_id') IS DISTINCT FROM 'number' THEN
            RAISE EXCEPTION 'Некорректная ссылка на параметр компонента';
        END IF;
        slot_key := p_expression->'slot_param'->>'slot';
        param_key := ((p_expression->'slot_param'->>'param_id')::NUMERIC)::INTEGER::TEXT;
        IF NOT (p_context ? slot_key) THEN
            RAISE EXCEPTION 'Не выбран компонент в позиции «%»', slot_key;
        END IF;
        entry := p_context->slot_key;
        IF NOT ((entry->'params') ? param_key) THEN
            RAISE EXCEPTION 'У компонента «%» не заполнен параметр «%»',
                            entry->>'component_name', COALESCE(entry->'param_names'->>param_key, param_key);
        END IF;
        RETURN entry->'params'->param_key;
    END IF;
    IF p_expression ? 'total_weight' AND p_expression - 'total_weight' = '{}'::JSONB THEN
        SELECT COALESCE(SUM((e.value->>'weight_kg')::NUMERIC * (e.value->>'quantity')::NUMERIC), 0) INTO total FROM jsonb_each(p_context) AS e(key, value);
        RETURN to_jsonb(total);
    END IF;
    IF p_expression ? 'arg' AND p_expression - 'arg' = '{}'::JSONB THEN
        IF jsonb_typeof(p_expression->'arg') IS DISTINCT FROM 'string'
           OR NOT (p_formal_arguments ? (p_expression->>'arg')) THEN
            RAISE EXCEPTION 'Неизвестный формальный аргумент: %', p_expression->>'arg';
        END IF;
        RETURN p_formal_arguments->(p_expression->>'arg');
    END IF;
    IF p_expression ? 'call' AND p_expression - 'call' - 'args' = '{}'::JSONB THEN
        IF jsonb_typeof(p_expression->'call') IS DISTINCT FROM 'number'
           OR jsonb_typeof(p_expression->'args') IS DISTINCT FROM 'array' THEN
            RAISE EXCEPTION 'Некорректный вызов функции';
        END IF;
        SELECT * INTO function_row FROM configuration_function
        WHERE id = (p_expression->>'call')::INTEGER;
        IF NOT FOUND THEN RAISE EXCEPTION 'Функция не найдена в библиотеке'; END IF;
        IF jsonb_array_length(p_expression->'args') <> jsonb_array_length(function_row.arguments) THEN
            RAISE EXCEPTION 'Неверное количество аргументов функции «%»', function_row.name;
        END IF;
        FOR formal, position IN
            SELECT e.argument, e.ordinal::INTEGER
            FROM jsonb_array_elements(function_row.arguments) WITH ORDINALITY AS e(argument, ordinal)
        LOOP
            actual := p_expression->'args'->(position - 1);
            value := eval_configuration_expression(actual, p_parameters, p_product_id, p_formal_arguments, p_depth + 1, p_context);
            CASE formal->>'type'
                WHEN 'number' THEN
                    IF jsonb_typeof(value) <> 'number' THEN RAISE EXCEPTION 'Аргумент «%» должен быть числом', formal->>'label'; END IF;
                WHEN 'integer' THEN
                    IF jsonb_typeof(value) <> 'number' OR value::NUMERIC <> trunc(value::NUMERIC) THEN
                        RAISE EXCEPTION 'Аргумент «%» должен быть целым числом', formal->>'label';
                    END IF;
                WHEN 'text' THEN
                    IF jsonb_typeof(value) <> 'string' THEN RAISE EXCEPTION 'Аргумент «%» должен быть текстом', formal->>'label'; END IF;
                WHEN 'boolean' THEN
                    IF jsonb_typeof(value) <> 'boolean' THEN RAISE EXCEPTION 'Аргумент «%» должен быть логическим', formal->>'label'; END IF;
                ELSE RAISE EXCEPTION 'Неизвестный тип формального аргумента';
            END CASE;
            actual_arguments := actual_arguments || jsonb_build_object(formal->>'key', value);
        END LOOP;
        RETURN eval_configuration_expression(
            function_row.expression, p_parameters, p_product_id, actual_arguments, p_depth + 1, p_context
        );
    END IF;
    IF p_expression ? 'param' OR p_expression ? 'const' THEN
        RETURN eval_configuration_node(p_expression, p_parameters, p_depth);
    END IF;
    op := p_expression->>'op';
    args := p_expression->'args';
    IF jsonb_typeof(p_expression->'op') IS DISTINCT FROM 'string'
       OR jsonb_typeof(args) IS DISTINCT FROM 'array'
       OR p_expression - 'op' - 'args' <> '{}'::JSONB THEN
        RAISE EXCEPTION 'Некорректный узел операции';
    END IF;
    IF op IN ('and', 'or') THEN
        IF jsonb_array_length(args) < 2 THEN RAISE EXCEPTION 'Операции И/ИЛИ требуют минимум два аргумента'; END IF;
        FOR arg IN SELECT e.item FROM jsonb_array_elements(args) AS e(item) LOOP
            value := eval_configuration_expression(arg, p_parameters, p_product_id, p_formal_arguments, p_depth + 1, p_context);
            IF jsonb_typeof(value) <> 'boolean' THEN RAISE EXCEPTION 'Для И/ИЛИ нужны логические аргументы'; END IF;
            IF (op = 'and' AND value = 'false'::JSONB) OR (op = 'or' AND value = 'true'::JSONB) THEN RETURN value; END IF;
        END LOOP;
        RETURN to_jsonb(op = 'and');
    END IF;
    IF op = 'if' THEN
        IF jsonb_array_length(args) <> 3 THEN RAISE EXCEPTION 'Операция если требует три аргумента'; END IF;
        value := eval_configuration_expression(args->0, p_parameters, p_product_id, p_formal_arguments, p_depth + 1, p_context);
        IF jsonb_typeof(value) <> 'boolean' THEN RAISE EXCEPTION 'Условие если должно быть логическим'; END IF;
        RETURN eval_configuration_expression(
            args->(CASE WHEN value = 'true'::JSONB THEN 1 ELSE 2 END),
            p_parameters, p_product_id, p_formal_arguments, p_depth + 1, p_context
        );
    END IF;
    FOR arg IN SELECT e.item FROM jsonb_array_elements(args) AS e(item) LOOP
        value := eval_configuration_expression(arg, p_parameters, p_product_id, p_formal_arguments, p_depth + 1, p_context);
        evaluated_args := evaluated_args || jsonb_build_array(jsonb_build_object('const', value));
    END LOOP;
    RETURN eval_configuration_node(jsonb_build_object('op', op, 'args', evaluated_args), p_parameters, p_depth);
END;
$$;

-- Совместимость со старыми вызовами без контекста компонентов
CREATE OR REPLACE FUNCTION eval_configuration_expression(
    p_expression JSONB, p_parameters JSONB, p_product_id INTEGER,
    p_formal_arguments JSONB, p_depth INTEGER
)
RETURNS JSONB LANGUAGE plpgsql STABLE AS $$
BEGIN
    RETURN eval_configuration_expression(p_expression, p_parameters, p_product_id, p_formal_arguments, p_depth, '{}'::JSONB);
END;
$$;

-- =====================================================
-- 16.4. Детальный отчёт о проверке конфигурации
-- =====================================================
ALTER TABLE configuration_rule ADD COLUMN IF NOT EXISTS description TEXT NOT NULL DEFAULT '';

CREATE OR REPLACE FUNCTION check_configuration_report(p_product_id INTEGER, p_parameters JSONB, p_components JSONB DEFAULT '{}'::JSONB)
RETURNS JSONB LANGUAGE plpgsql STABLE AS $$
DECLARE
    specs JSONB;
    spec JSONB;
    param_key TEXT;
    kind TEXT;
    val JSONB;
    label TEXT;
    slot RECORD;
    comp_id INTEGER;
    prod RECORD;
    missing TEXT[];
    issues JSONB := '[]'::JSONB;
    valid_components JSONB := '{}'::JSONB;
    context JSONB;
    rule RECORD;
    result JSONB;
    involved JSONB;
    k TEXT;
    rec TEXT;
BEGIN
    SELECT parameters INTO specs FROM configuration_template WHERE product_id = p_product_id;
    IF NOT FOUND THEN RAISE EXCEPTION 'Для изделия % не настроен конфигуратор', p_product_id; END IF;
    IF jsonb_typeof(p_parameters) IS DISTINCT FROM 'object' THEN
        RAISE EXCEPTION 'Значения параметров должны быть объектом JSON';
    END IF;
    IF jsonb_typeof(p_components) IS DISTINCT FROM 'object' THEN
        RAISE EXCEPTION 'Компоненты должны быть объектом JSON';
    END IF;

    FOR param_key IN SELECT key FROM jsonb_object_keys(p_parameters) AS t(key) LOOP
        IF NOT EXISTS (SELECT FROM jsonb_array_elements(specs) AS s(value) WHERE value->>'key' = param_key) THEN
            issues := issues || jsonb_build_array(jsonb_build_object(
                'kind', 'parameter', 'param', param_key,
                'message', 'Параметр «' || param_key || '» отсутствует в шаблоне',
                'recommendation', 'Удалите лишний параметр из конфигурации'));
        END IF;
    END LOOP;

    FOR spec IN SELECT value FROM jsonb_array_elements(specs) LOOP
        param_key := spec->>'key';
        kind := spec->>'type';
        val := p_parameters->param_key;
        label := COALESCE(spec->>'label', param_key);
        IF val IS NULL OR val = 'null'::JSONB THEN
            IF COALESCE((spec->>'required')::BOOLEAN, TRUE) THEN
                issues := issues || jsonb_build_array(jsonb_build_object(
                    'kind', 'parameter', 'param', param_key,
                    'message', 'Укажите параметр «' || label || '»',
                    'recommendation', 'Заполните обязательный параметр «' || label || '»'));
            END IF;
            CONTINUE;
        END IF;
        IF (kind IN ('number', 'integer') AND jsonb_typeof(val) <> 'number') OR
           (kind IN ('text', 'enum') AND jsonb_typeof(val) <> 'string') OR
           (kind = 'boolean' AND jsonb_typeof(val) <> 'boolean') THEN
            issues := issues || jsonb_build_array(jsonb_build_object(
                'kind', 'parameter', 'param', param_key,
                'message', 'Неверный тип значения параметра «' || label || '»: ожидается ' || kind,
                'recommendation', 'Укажите значение подходящего типа'));
            CONTINUE;
        END IF;
        IF kind IN ('number', 'integer') THEN
            IF kind = 'integer' AND val::NUMERIC <> trunc(val::NUMERIC) THEN
                issues := issues || jsonb_build_array(jsonb_build_object(
                    'kind', 'parameter', 'param', param_key,
                    'message', 'Параметр «' || label || '» должен быть целым числом',
                    'recommendation', 'Укажите целое значение'));
                CONTINUE;
            END IF;
            IF (spec ? 'min' AND val::NUMERIC < (spec->'min')::NUMERIC) OR
               (spec ? 'max' AND val::NUMERIC > (spec->'max')::NUMERIC) THEN
                issues := issues || jsonb_build_array(jsonb_build_object(
                    'kind', 'parameter', 'param', param_key,
                    'message', 'Значение параметра «' || label || '» находится за пределами допустимого диапазона',
                    'recommendation', 'Укажите значение в диапазоне [' || COALESCE(spec->>'min', '−∞') || '; ' || COALESCE(spec->>'max', '+∞') || ']'));
            END IF;
        ELSIF kind = 'enum' AND NOT (spec->'choices' @> jsonb_build_array(val)) THEN
            issues := issues || jsonb_build_array(jsonb_build_object(
                'kind', 'parameter', 'param', param_key,
                'message', 'Недопустимое значение перечисления «' || label || '»',
                'recommendation', 'Выберите значение из списка допустимых'));
        END IF;
    END LOOP;

    FOR param_key IN SELECT key FROM jsonb_object_keys(p_components) AS t(key) LOOP
        IF NOT EXISTS (SELECT 1 FROM configuration_slot WHERE product_id = p_product_id AND key = param_key) THEN
            issues := issues || jsonb_build_array(jsonb_build_object(
                'kind', 'slot', 'slot', param_key,
                'message', 'Позиция «' || param_key || '» отсутствует в шаблоне',
                'recommendation', 'Удалите лишнюю позицию из конфигурации'));
        END IF;
    END LOOP;

    FOR slot IN SELECT * FROM configuration_slot WHERE product_id = p_product_id ORDER BY position_no, id LOOP
        IF NOT (p_components ? slot.key) OR p_components->slot.key = 'null'::JSONB THEN
            IF slot.is_required THEN
                issues := issues || jsonb_build_array(jsonb_build_object(
                    'kind', 'slot', 'slot', slot.key,
                    'message', 'Выберите компонент «' || slot.label || '»',
                    'recommendation', 'Подберите компонент из библиотеки для позиции «' || slot.label || '»'));
            END IF;
            CONTINUE;
        END IF;
        IF jsonb_typeof(p_components->slot.key) <> 'number'
           OR (p_components->>slot.key)::NUMERIC <> trunc((p_components->>slot.key)::NUMERIC) THEN
            issues := issues || jsonb_build_array(jsonb_build_object(
                'kind', 'component', 'slot', slot.key,
                'message', 'Некорректный идентификатор компонента в позиции «' || slot.label || '»',
                'recommendation', 'Выберите компонент из библиотеки'));
            CONTINUE;
        END IF;
        comp_id := (p_components->>slot.key)::INTEGER;
        SELECT * INTO prod FROM product WHERE id = comp_id;
        IF NOT FOUND THEN
            issues := issues || jsonb_build_array(jsonb_build_object(
                'kind', 'component', 'slot', slot.key,
                'message', 'Компонент с id=' || comp_id || ' не найден в библиотеке',
                'recommendation', 'Выберите существующий компонент'));
            CONTINUE;
        END IF;
        IF NOT class_in_subtree(prod.classifier_node_id, slot.classifier_node_id) THEN
            issues := issues || jsonb_build_array(jsonb_build_object(
                'kind', 'component', 'slot', slot.key,
                'message', 'Компонент «' || prod.name || '» не относится к классу позиции «' || slot.label || '»',
                'recommendation', 'Выберите компонент класса «' || (SELECT name FROM classifier_node WHERE id = slot.classifier_node_id) || '» или его подкласса'));
            CONTINUE;
        END IF;
        missing := component_missing_required_params(comp_id);
        IF missing <> ARRAY[]::TEXT[] THEN
            issues := issues || jsonb_build_array(jsonb_build_object(
                'kind', 'component', 'slot', slot.key,
                'message', 'У компонента «' || prod.name || '» не заполнены обязательные параметры: ' || array_to_string(missing, ', '),
                'recommendation', 'Заполните параметры компонента в справочнике или выберите другой компонент'));
            CONTINUE;
        END IF;
        valid_components := valid_components || jsonb_build_object(slot.key, comp_id);
    END LOOP;

    context := configuration_context(p_product_id, valid_components);

    FOR rule IN SELECT id, name, description, expression FROM configuration_rule WHERE product_id = p_product_id ORDER BY id LOOP
        involved := '[]'::JSONB;
        BEGIN
            result := eval_configuration_expression(rule.expression, p_parameters, p_product_id, '{}'::JSONB, 1, context);
            IF jsonb_typeof(result) IS DISTINCT FROM 'boolean' THEN
                issues := issues || jsonb_build_array(jsonb_build_object(
                    'kind', 'rule', 'rule', rule.name,
                    'message', 'Ограничение «' || rule.name || '» должно возвращать логическое значение',
                    'recommendation', 'Исправьте выражение ограничения'));
                CONTINUE;
            END IF;
            IF result = 'true'::JSONB THEN CONTINUE; END IF;
        EXCEPTION WHEN raise_exception OR data_exception THEN
            issues := issues || jsonb_build_array(jsonb_build_object(
                'kind', 'rule', 'rule', rule.name,
                'message', 'Ошибка в ограничении «' || rule.name || '»: ' || SQLERRM,
                'recommendation', 'Проверьте заполнение параметров и выбор компонентов'));
            CONTINUE;
        END;
        FOR k IN SELECT DISTINCT unnest(configuration_expression_slots(rule.expression)) LOOP
            involved := involved || jsonb_build_array(jsonb_build_object(
                'key', k,
                'label', (SELECT cs.label FROM configuration_slot cs WHERE cs.product_id = p_product_id AND cs.key = k),
                'component_id', (context->k->>'component_id')::INTEGER,
                'component_name', context->k->>'component_name'));
        END LOOP;
        rec := CASE WHEN btrim(rule.description) <> '' THEN rule.description
                    ELSE 'Измените компоненты или значения параметров так, чтобы ограничение выполнялось' END;
        issues := issues || jsonb_build_array(jsonb_build_object(
            'kind', 'rule', 'rule', rule.name,
            'message', 'Нарушено ограничение «' || rule.name || '»',
            'slots', involved,
            'recommendation', rec));
    END LOOP;

    RETURN jsonb_build_object('valid', jsonb_array_length(issues) = 0, 'issues', issues);
END;
$$;

-- Проверка с компонентами: бросает первое нарушение (совместимо с прежним поведением)
CREATE OR REPLACE FUNCTION check_constraints(p_product_id INTEGER, p_parameters JSONB, p_components JSONB)
RETURNS BOOLEAN LANGUAGE plpgsql STABLE AS $$
DECLARE
    report JSONB;
BEGIN
    report := check_configuration_report(p_product_id, p_parameters, p_components);
    IF (report->>'valid')::BOOLEAN IS NOT TRUE THEN
        RAISE EXCEPTION '%', report->'issues'->0->>'message';
    END IF;
    RETURN TRUE;
END;
$$;

CREATE OR REPLACE FUNCTION check_constraints(p_product_id INTEGER, p_parameters JSONB)
RETURNS BOOLEAN LANGUAGE plpgsql STABLE AS $$
BEGIN
    RETURN check_constraints(p_product_id, p_parameters, '{}'::JSONB);
END;
$$;

-- =====================================================
-- 16.5. Вариант исполнения с компонентами
-- =====================================================
CREATE OR REPLACE FUNCTION create_variant(p_product_id INTEGER, p_parameters JSONB, p_components JSONB)
RETURNS INTEGER LANGUAGE plpgsql AS $$
DECLARE
    variant INTEGER;
    expected JSONB;
    components JSONB;
BEGIN
    PERFORM 1 FROM configuration_template WHERE product_id = p_product_id FOR NO KEY UPDATE;
    -- null в опциональной позиции означает «не выбрано»: убираем такие ключи
    components := COALESCE(
        (SELECT jsonb_object_agg(key, value) FROM jsonb_each(p_components) WHERE value <> 'null'::JSONB),
        '{}'::JSONB);
    PERFORM check_constraints(p_product_id, p_parameters, components);
    expected := CASE WHEN components = '{}'::JSONB THEN NULL ELSE components END;
    SELECT v.id INTO variant FROM configuration_variant v
    WHERE v.product_id = p_product_id AND v.parameters = p_parameters
      AND (SELECT jsonb_object_agg(s.key, vc.component_id)
           FROM configuration_variant_component vc JOIN configuration_slot s ON s.id = vc.slot_id
           WHERE vc.variant_id = v.id) IS NOT DISTINCT FROM expected
    ORDER BY v.id LIMIT 1;
    IF variant IS NULL THEN
        INSERT INTO configuration_variant(product_id, parameters) VALUES (p_product_id, p_parameters)
        RETURNING id INTO variant;
        INSERT INTO configuration_variant_component(variant_id, slot_id, component_id)
        SELECT variant, s.id, (components->>s.key)::INTEGER
        FROM configuration_slot s WHERE s.product_id = p_product_id AND components ? s.key;
    END IF;
    RETURN variant;
END;
$$;

CREATE OR REPLACE FUNCTION create_variant(p_product_id INTEGER, p_parameters JSONB)
RETURNS INTEGER LANGUAGE plpgsql AS $$
BEGIN
    RETURN create_variant(p_product_id, p_parameters, '{}'::JSONB);
END;
$$;

-- =====================================================
-- 16.6. Итоговые документы варианта: спецификация и ведомость материалов
-- =====================================================
CREATE OR REPLACE FUNCTION variant_bom(p_variant_id INTEGER)
RETURNS TABLE (
    lvl INTEGER, slot_key TEXT, slot_label TEXT, component_id INTEGER,
    designation VARCHAR, name TEXT, product_type_code VARCHAR,
    quantity NUMERIC, unit TEXT, path INTEGER[]
) LANGUAGE sql STABLE AS $$
    WITH rows AS (
        SELECT 0 AS lvl, NULL::TEXT AS slot_key, NULL::TEXT AS slot_label, p.id AS component_id,
               p.designation, p.name, p.product_type_code, 1::NUMERIC AS quantity, u.symbol AS unit,
               ARRAY[p.id] AS path, 0 AS slot_pos
        FROM configuration_variant v
        JOIN product p ON p.id = v.product_id
        LEFT JOIN unit u ON u.id = p.unit_id
        WHERE v.id = p_variant_id
        UNION ALL
        SELECT 1, s.key, s.label, c.id, c.designation, c.name, c.product_type_code,
               trim_scale(s.quantity), cu.symbol, ARRAY[v.product_id, c.id], s.position_no
        FROM configuration_variant v
        JOIN configuration_variant_component vc ON vc.variant_id = v.id
        JOIN configuration_slot s ON s.id = vc.slot_id
        JOIN product c ON c.id = vc.component_id
        LEFT JOIN unit cu ON cu.id = c.unit_id
        WHERE v.id = p_variant_id
        UNION ALL
        SELECT f.lvl + 1, s.key, s.label, f.component_id, f.designation, f.name, f.product_type_code,
               trim_scale(s.quantity * f.total_quantity), f.total_unit, ARRAY[v.product_id] || f.path, s.position_no
        FROM configuration_variant v
        JOIN configuration_variant_component vc ON vc.variant_id = v.id
        JOIN configuration_slot s ON s.id = vc.slot_id
        CROSS JOIN LATERAL find_bom(vc.component_id) f
        WHERE v.id = p_variant_id
    )
    SELECT lvl, slot_key, slot_label, component_id, designation, name, product_type_code, quantity, unit, path
    FROM rows ORDER BY slot_pos, path;
$$;

CREATE OR REPLACE FUNCTION variant_materials(p_variant_id INTEGER, p_q DOUBLE PRECISION DEFAULT 1)
RETURNS TABLE (
    component_id INTEGER, designation VARCHAR, name TEXT,
    classifier_node_id INTEGER, class_name TEXT, product_type_code VARCHAR,
    total_quantity NUMERIC, unit TEXT, total_cost NUMERIC
) LANGUAGE sql STABLE AS $$
    WITH leaf AS (
        SELECT c.id AS component_id, c.designation, c.name, c.classifier_node_id, c.product_type_code,
               s.quantity * p_q::NUMERIC AS qty, cu.symbol AS unit, c.price
        FROM configuration_variant_component vc
        JOIN configuration_slot s ON s.id = vc.slot_id
        JOIN product c ON c.id = vc.component_id
        LEFT JOIN unit cu ON cu.id = c.unit_id
        WHERE vc.variant_id = p_variant_id AND NOT EXISTS (SELECT 1 FROM bom_effective(c.id))
        UNION ALL
        SELECT r.component_id, r.designation, r.name, r.classifier_node_id, r.product_type_code,
               r.total_quantity, r.unit, c.price
        FROM configuration_variant_component vc
        JOIN configuration_slot s ON s.id = vc.slot_id
        CROSS JOIN LATERAL calc_bom(vc.component_id, s.quantity * p_q) r
        JOIN product c ON c.id = r.component_id
        WHERE vc.variant_id = p_variant_id
    )
    SELECT l.component_id, l.designation, l.name, l.classifier_node_id, cn.name, l.product_type_code,
           trim_scale(SUM(l.qty)), l.unit, ROUND(SUM(l.qty * l.price), 2)
    FROM leaf l JOIN classifier_node cn ON cn.id = l.classifier_node_id
    GROUP BY l.component_id, l.designation, l.name, l.classifier_node_id, cn.name, l.product_type_code, l.unit
    ORDER BY cn.name, l.name;
$$;

-- =====================================================
-- 16.7. Правила по умолчанию (библиотека базовых правил совместимости)
-- =====================================================
CREATE TABLE IF NOT EXISTS configuration_default_rule (
    id SERIAL PRIMARY KEY,
    name TEXT NOT NULL CHECK (btrim(name) <> ''),
    expression JSONB NOT NULL CHECK (jsonb_typeof(expression) = 'object'),
    description TEXT NOT NULL DEFAULT ''
);
CREATE UNIQUE INDEX IF NOT EXISTS configuration_default_rule_name_ci_idx ON configuration_default_rule(lower(name));

-- =====================================================
-- 16.8. Шаблон параметров: обязательность и группы
-- =====================================================
CREATE OR REPLACE FUNCTION check_configuration_template()
RETURNS TRIGGER LANGUAGE plpgsql AS $$
DECLARE
    spec JSONB;
    param_key TEXT;
    kind TEXT;
    used_keys TEXT[] := ARRAY[]::TEXT[];
BEGIN
    IF TG_OP = 'INSERT' THEN
        PERFORM 1 FROM product WHERE id = NEW.product_id FOR NO KEY UPDATE;
        IF NOT EXISTS (
            SELECT 1 FROM product p
            JOIN product_type pt ON pt.code = p.product_type_code
            WHERE p.id = NEW.product_id AND pt.can_have_bom
        ) THEN
            RAISE EXCEPTION 'Конфигуратор допустим только для изделий, у которых может быть состав (деталь, сборка, комплект, комплекс)';
        END IF;
        IF EXISTS (
            SELECT 1 FROM product p
            JOIN classifier_node cn ON cn.id = p.classifier_node_id
            WHERE p.id = NEW.product_id
              AND EXISTS (SELECT 1 FROM classifier_node child WHERE child.parent_id = cn.id)
        ) THEN
            RAISE EXCEPTION 'Конфигуратор создаётся только для терминального класса изделия';
        END IF;
        IF EXISTS (SELECT FROM customer_order_line WHERE product_id = NEW.product_id AND variant_id IS NULL) THEN
            RAISE EXCEPTION 'Нельзя включить конфигуратор для изделия, уже включённого в заказ без варианта';
        END IF;
    END IF;
    IF jsonb_typeof(NEW.parameters) IS DISTINCT FROM 'array' THEN
        RAISE EXCEPTION 'Состав параметров должен быть массивом JSON';
    END IF;
    FOR spec IN SELECT value FROM jsonb_array_elements(NEW.parameters) LOOP
        param_key := spec->>'key';
        kind := spec->>'type';
        IF jsonb_typeof(spec->'key') IS DISTINCT FROM 'string' OR btrim(param_key) = ''
            OR jsonb_typeof(spec->'label') IS DISTINCT FROM 'string' OR btrim(spec->>'label') = '' THEN
            RAISE EXCEPTION 'У каждого параметра должны быть строковый ключ и название';
        END IF;
        IF param_key = ANY(used_keys) THEN RAISE EXCEPTION 'Повторный ключ параметра: %', param_key; END IF;
        used_keys := array_append(used_keys, param_key);
        IF kind IS NULL OR kind NOT IN ('number', 'integer', 'text', 'enum', 'boolean') THEN
            RAISE EXCEPTION 'Неизвестный тип параметра «%»', param_key;
        END IF;
        IF spec ? 'required' AND jsonb_typeof(spec->'required') <> 'boolean' THEN
            RAISE EXCEPTION 'Признак обязательности параметра «%» должен быть логическим', param_key;
        END IF;
        IF spec ? 'group' AND (jsonb_typeof(spec->'group') <> 'string' OR btrim(spec->>'group') = '') THEN
            RAISE EXCEPTION 'Группа параметра «%» должна быть непустой строкой', param_key;
        END IF;
        IF (spec ? 'min' AND jsonb_typeof(spec->'min') <> 'number') OR
           (spec ? 'max' AND jsonb_typeof(spec->'max') <> 'number') OR
           (spec ?| ARRAY['min', 'max'] AND kind NOT IN ('number', 'integer')) THEN
            RAISE EXCEPTION 'Границы параметра «%» допустимы только для числового типа и должны быть числами', param_key;
        END IF;
        IF (spec->'min')::NUMERIC > (spec->'max')::NUMERIC THEN
            RAISE EXCEPTION 'Нижняя граница параметра «%» больше верхней', param_key;
        END IF;
        IF kind = 'enum' THEN
            IF jsonb_typeof(spec->'choices') IS DISTINCT FROM 'array' THEN
                RAISE EXCEPTION 'Для параметра «%» требуется список вариантов', param_key;
            END IF;
            IF jsonb_array_length(spec->'choices') = 0 OR EXISTS (
                SELECT FROM jsonb_array_elements(spec->'choices') AS e(value)
                WHERE jsonb_typeof(value) <> 'string' OR btrim(value #>> '{}') = ''
            ) THEN
                RAISE EXCEPTION 'Список вариантов параметра «%» должен содержать непустые строки', param_key;
            END IF;
        END IF;
    END LOOP;
    RETURN NEW;
END;
$$;

-- =====================================================
-- 16.9. Демо: конструктор варёной колбасы на существующем справочнике
-- =====================================================
-- Новые классы только там, где справочнику не хватало детализации:
-- оболочка и клипсы внутри «Оболочка и упаковка».
INSERT INTO classifier_node (id, parent_id, name, unit, sort_order) VALUES
(100, 24, 'Оболочка', 'шт', 1),
(101, 100, 'Оболочка полиамидная', 'шт', 1),
(102, 24, 'Клипсы', 'шт', 2)
ON CONFLICT (id) DO NOTHING;

-- Перечисление оболочки одно: «Тип оболочки» на классе «Оболочка».
-- Значения типа и материала оболочки объединены в нём.
UPDATE enum_definition SET classifier_node_id = 100, description = 'Тип оболочки' WHERE id = 3;
INSERT INTO enum_value (enum_definition_id, value_str, sort_order)
SELECT 3, v.value_str, v.sort_order
FROM (VALUES
    ('Полиамид', 7),
    ('Коллаген', 8)
) v(value_str, sort_order)
WHERE NOT EXISTS (
    SELECT 1 FROM enum_value ev WHERE ev.enum_definition_id = 3 AND ev.value_str = v.value_str
);

INSERT INTO parameter_definition (id, classifier_node_id, name, unit_id, value_type, sort_order, is_required, param_group, overrides_id) VALUES
(100, 21, 'Вес', 2, 'real', 4, FALSE, 'Массогабаритные характеристики', NULL),
(101, 100, 'Материал', NULL, 'enum', 2, TRUE, 'Материал', NULL),
(102, 100, 'Термостойкость', 6, 'real', 3, TRUE, 'Термообработка', NULL),
(103, 100, 'Калибр', 3, 'real', 4, TRUE, 'Геометрические размеры', NULL),
(104, 102, 'Калибр', 3, 'real', 2, TRUE, 'Геометрические размеры', NULL),
(105, 25, 'Вес', 2, 'real', 3, FALSE, 'Массогабаритные характеристики', NULL),
(106, 101, 'Вес', 2, 'real', 1, TRUE, 'Массогабаритные характеристики', 100),
(107, 101, 'Материал', NULL, 'enum', 2, TRUE, 'Материал', 101)
ON CONFLICT (id) DO NOTHING;

INSERT INTO parameter_numeric_constraint (parameter_definition_id, min_value, max_value) VALUES
(100, 0.001, 100),
(102, 50, 150),
(103, 20, 200),
(104, 20, 200),
(105, 0.01, 50),
(106, 0.01, 0.05)
ON CONFLICT (parameter_definition_id) DO NOTHING;

INSERT INTO parameter_enum_allowed (parameter_definition_id, enum_value_id)
SELECT 107, id FROM enum_value WHERE enum_definition_id = 3 AND value_str = 'Полиамид'
ON CONFLICT DO NOTHING;

-- Детализация существующих изделий: оболочка и клипса попадают в свои подклассы
UPDATE product SET classifier_node_id = 101 WHERE id = 12;
UPDATE product SET classifier_node_id = 102 WHERE id = 13;

INSERT INTO product (id, classifier_node_id, name, price, supplier, weight_gram, designation, product_type_code, unit_id) VALUES
(201, 100, 'Оболочка натуральная Ø45', 60, 'ООО «Атлантис-Пак»', 30, 'УП-01.003', 'purchased', 12),
(202, 102, 'Клипса алюминиевая Ø45', 1, 'ООО «Поли-клип»', 1, 'УП-01.004', 'purchased', 12),
(210, 12, 'Колбаса варёная «Классическая»', 0, 'Собственное производство', 0, 'КЛ-08.001', 'assembly', 12)
ON CONFLICT (id) DO NOTHING;

INSERT INTO product_parameter_value (product_id, parameter_definition_id, value_real, value_enum_id)
SELECT v.product_id, v.param_id, v.value_real, v.value_enum::integer
FROM (VALUES
    (12, 106, 0.02, NULL),
    (12, 102, 100, NULL),
    (12, 103, 60, NULL),
    (201, 100, 0.03, NULL),
    (201, 102, 75, NULL),
    (201, 103, 45, NULL),
    (13, 104, 60, NULL),
    (202, 104, 45, NULL),
    (14, 105, 1.0, NULL)
) v(product_id, param_id, value_real, value_enum)
ON CONFLICT (product_id, parameter_definition_id) DO NOTHING;

-- Значения перечислений берём по имени: идентификаторы зависят от порядка вставки.
INSERT INTO product_parameter_value (product_id, parameter_definition_id, value_enum_id)
SELECT 12, 107, id FROM enum_value WHERE enum_definition_id = 3 AND value_str = 'Полиамид'
ON CONFLICT (product_id, parameter_definition_id) DO NOTHING;
INSERT INTO product_parameter_value (product_id, parameter_definition_id, value_enum_id)
SELECT 201, 101, id FROM enum_value WHERE enum_definition_id = 3 AND value_str = 'Натуральная'
ON CONFLICT (product_id, parameter_definition_id) DO NOTHING;

INSERT INTO configuration_template (product_id, parameters) VALUES
(210, '[
    {"key": "brew_temp", "label": "Температура варки, °C", "type": "number", "min": 70, "max": 120, "required": true, "group": "Термообработка"},
    {"key": "packaging", "label": "Вид упаковки", "type": "enum", "choices": ["Вакуумная", "Плёнка", "Без упаковки"], "required": false, "group": "Упаковка"}
]'::JSONB)
ON CONFLICT (product_id) DO NOTHING;

INSERT INTO configuration_slot (product_id, key, label, classifier_node_id, is_required, quantity, position_no) VALUES
(210, 'casing', 'Оболочка', 100, TRUE, 1, 1),
(210, 'farsh', 'Фарш', 25, TRUE, 1, 2),
(210, 'clip', 'Клипсы', 102, TRUE, 2, 3),
(210, 'spices', 'Специи', 23, FALSE, 1, 4)
ON CONFLICT (product_id, key) DO NOTHING;

INSERT INTO configuration_rule (product_id, name, expression, description)
SELECT 210, v.name, v.expression::JSONB, v.description
FROM (VALUES
    ('Совместимость оболочки и клипс',
     '{"op":"eq","args":[{"slot_param":{"slot":"casing","param_id":103}},{"slot_param":{"slot":"clip","param_id":104}}]}',
     'Подберите клипсы под калибр оболочки'),
    ('Доля фарша в батоне',
     '{"op":"gte","args":[{"slot_param":{"slot":"farsh","param_id":105}},{"op":"mul","args":[{"const":0.8},{"total_weight":{}}]}]}',
     'Увеличьте массу фарша или уменьшите массу остальных компонентов'),
    ('Материал оболочки',
     '{"op":"in","args":[{"slot_param":{"slot":"casing","param_id":101}},{"const":["Натуральная","Полиамид"]}]}',
     'Допустимы натуральная и полиамидная оболочки'),
    ('Термостойкость оболочки',
     '{"op":"gte","args":[{"slot_param":{"slot":"casing","param_id":102}},{"param":"brew_temp"}]}',
     'Выберите оболочку, выдерживающую температуру варки, или снизьте температуру')
) v(name, expression, description)
WHERE NOT EXISTS (SELECT 1 FROM configuration_rule r WHERE r.product_id = 210 AND lower(r.name) = lower(v.name));

INSERT INTO configuration_default_rule (name, expression, description) VALUES
('Совместимость оболочки и клипс',
 '{"op":"eq","args":[{"slot_param":{"slot":"casing","param_id":103}},{"slot_param":{"slot":"clip","param_id":104}}]}'::JSONB,
 'Подберите клипсы под калибр оболочки'),
('Материал оболочки',
 '{"op":"in","args":[{"slot_param":{"slot":"casing","param_id":101}},{"const":["Натуральная","Полиамид"]}]}'::JSONB,
 'Допустимы натуральная и полиамидная оболочки'),
('Температура варки не выше 95 °C',
 '{"op":"lte","args":[{"param":"brew_temp"},{"const":95}]}'::JSONB,
 'Снизьте температуру варки: допускается не выше 95 °C')
ON CONFLICT (lower(name)) DO NOTHING;


-- =====================================================
-- 16.11. Демо: шаблоны ещё девяти колбас и набора
-- =====================================================
DO $$
DECLARE
    v_params JSONB := '[{"key": "brew_temp", "label": "Температура варки, °C", "type": "number", "min": 70, "max": 120, "required": true, "group": "Термообработка"}, {"key": "packaging", "label": "Вид упаковки", "type": "enum", "choices": ["Вакуумная", "Плёнка", "Без упаковки"], "required": false, "group": "Упаковка"}]';
    v_slots JSONB := '[{"key": "casing", "label": "Оболочка", "node_id": 100, "is_required": true, "qty": 1, "pos": 0}, {"key": "farsh", "label": "Фарш", "node_id": 25, "is_required": true, "qty": 1, "pos": 1}, {"key": "clip", "label": "Клипсы", "node_id": 102, "is_required": true, "qty": 2, "pos": 2}, {"key": "spices", "label": "Специи", "node_id": 23, "is_required": false, "qty": 1, "pos": 3}]';
    v_kit_params JSONB := '[{"key": "packaging", "label": "Упаковка набора", "type": "enum", "choices": ["Подарочная", "Плёнка"], "required": false, "group": "Упаковка"}]';
    v_kit_slots JSONB := '[{"key": "boiled", "label": "Колбаса варёная", "node_id": 12, "is_required": true, "qty": 1, "pos": 0}, {"key": "liver", "label": "Колбаса ливерная", "node_id": 15, "is_required": true, "qty": 1, "pos": 1}]';
    v_product INTEGER;
BEGIN
    FOREACH v_product IN ARRAY ARRAY[1, 2, 5, 16, 17, 18, 36, 46] LOOP
        INSERT INTO configuration_template (product_id, parameters)
        VALUES (v_product, v_params)
        ON CONFLICT (product_id) DO NOTHING;

        INSERT INTO configuration_slot (product_id, key, label, classifier_node_id, is_required, quantity, position_no)
        SELECT v_product, s.key, s.label, s.node_id, s.is_required, s.qty, s.pos
        FROM jsonb_to_recordset(v_slots) AS s(key TEXT, label TEXT, node_id INTEGER, is_required BOOLEAN, qty NUMERIC, pos INTEGER)
        ON CONFLICT (product_id, key) DO NOTHING;

        INSERT INTO configuration_rule (product_id, name, expression, description)
        SELECT v_product, r.name, r.expression, r.description
        FROM (VALUES
            ('Совместимость оболочки и клипс', '{"op": "eq", "args": [{"slot_param": {"slot": "casing", "param_id": 103}}, {"slot_param": {"slot": "clip", "param_id": 104}}]}'::JSONB, 'Подберите клипсы под калибр оболочки'),
            ('Материал оболочки', '{"op": "in", "args": [{"slot_param": {"slot": "casing", "param_id": 101}}, {"const": ["Натуральная", "Полиамид"]}]}'::JSONB, 'Допустимы натуральная и полиамидная оболочки'),
            ('Доля фарша в батоне', '{"op": "gte", "args": [{"slot_param": {"slot": "farsh", "param_id": 105}}, {"op": "mul", "args": [{"const": 0.8}, {"total_weight": {}}]}]}'::JSONB, 'Увеличьте массу фарша или уменьшите массу остальных компонентов'),
            ('Термостойкость оболочки', '{"op": "gte", "args": [{"slot_param": {"slot": "casing", "param_id": 102}}, {"param": "brew_temp"}]}'::JSONB, 'Выберите оболочку, выдерживающую температуру варки, или снизьте температуру')
        ) AS r(name, expression, description)
        WHERE NOT EXISTS (
            SELECT 1 FROM configuration_rule cr
            WHERE cr.product_id = v_product AND lower(cr.name) = lower(r.name)
        );
    END LOOP;

    -- Набор «Мясная классика»: две позиции и проверка веса набора
    INSERT INTO configuration_template (product_id, parameters)
    VALUES (15, v_kit_params)
    ON CONFLICT (product_id) DO NOTHING;

    INSERT INTO configuration_slot (product_id, key, label, classifier_node_id, is_required, quantity, position_no)
    SELECT 15, s.key, s.label, s.node_id, s.is_required, s.qty, s.pos
    FROM jsonb_to_recordset(v_kit_slots) AS s(key TEXT, label TEXT, node_id INTEGER, is_required BOOLEAN, qty NUMERIC, pos INTEGER)
    ON CONFLICT (product_id, key) DO NOTHING;

    INSERT INTO configuration_rule (product_id, name, expression, description)
    SELECT 15, 'Вес набора', '{"op": "gte", "args": [{"total_weight": {}}, {"const": 0.8}]}'::JSONB, 'Выберите обе позиции набора'
    WHERE NOT EXISTS (
        SELECT 1 FROM configuration_rule WHERE product_id = 15 AND lower(name) = lower('Вес набора')
    );
END $$;

-- =====================================================
-- 16.10. Нормализация справочника: группы параметров
-- =====================================================
UPDATE parameter_definition pd
SET param_group = g.param_group
FROM (VALUES
    (1, 'Массовая доля белка', 'Пищевая ценность'),
    (1, 'Массовая доля жира', 'Пищевая ценность'),
    (1, 'Срок годности', 'Хранение'),
    (1, 'Температура хранения', 'Хранение'),
    (2, 'Температура варки', 'Термообработка'),
    (2, 'Время варки', 'Термообработка'),
    (2, 'Диаметр батона', 'Геометрические размеры'),
    (2, 'Содержание соли', 'Состав'),
    (3, 'Длительность копчения', 'Копчение'),
    (3, 'Выдержка после копчения', 'Копчение'),
    (3, 'Порода древесины', 'Копчение'),
    (4, 'Выдержка посола', 'Посол'),
    (4, 'Выход продукта', 'Выход'),
    (21, 'Массовая доля влаги', 'Состав'),
    (21, 'Срок хранения', 'Хранение'),
    (21, 'Температура хранения', 'Хранение'),
    (24, 'Длина единицы', 'Геометрические размеры'),
    (24, 'Количество в упаковке', 'Упаковка'),
    (25, 'Выход полуфабриката', 'Выход'),
    (25, 'Срок хранения', 'Хранение'),
    (26, 'Количество изделий', 'Состав набора'),
    (26, 'Масса набора', 'Состав набора')
) g(node_id, name, param_group)
WHERE pd.classifier_node_id = g.node_id AND pd.name = g.name AND pd.param_group IS NULL;

SELECT sync_id_sequences();
-- CONFIGURATION_V16_END
-- CONFIGURATION_V17_BEGIN
-- =====================================================
-- 17. Функции ограничений и их аргументы (ERD: FUN_COMP1, ARG_FUN1, CONST111)
-- =====================================================
CREATE TABLE IF NOT EXISTS constraint_function (
    id SERIAL PRIMARY KEY,
    source TEXT NOT NULL CHECK (source IN ('rule', 'default_rule', 'function')),
    source_id INTEGER NOT NULL,
    product_id INTEGER REFERENCES product(id) ON DELETE CASCADE,
    name TEXT NOT NULL,
    return_type TEXT NOT NULL CHECK (return_type IN ('boolean', 'number', 'text')),
    description TEXT NOT NULL DEFAULT '',
    UNIQUE (source, source_id)
);
COMMENT ON TABLE constraint_function IS 'FUN_COMP1 — функции ограничений: правила изделия, правила по умолчанию, функции библиотеки';
COMMENT ON COLUMN constraint_function.source IS 'rule — правило шаблона, default_rule — правило по умолчанию, function — функция библиотеки';
COMMENT ON COLUMN constraint_function.product_id IS 'изделие-шаблон для правил; NULL для общих правил и функций';

CREATE TABLE IF NOT EXISTS constraint_constant (
    id SERIAL PRIMARY KEY,
    function_id INTEGER NOT NULL REFERENCES constraint_function(id) ON DELETE CASCADE,
    value_type TEXT NOT NULL CHECK (value_type IN ('int', 'real', 'str', 'bool', 'list')),
    value_int INTEGER,
    value_real NUMERIC(20, 6),
    value_str TEXT,
    value_bool BOOLEAN,
    value_list JSONB,
    CHECK (
        (value_type = 'int'  AND value_int IS NOT NULL AND value_real IS NULL AND value_str IS NULL AND value_bool IS NULL AND value_list IS NULL)
        OR (value_type = 'real' AND value_int IS NULL AND value_real IS NOT NULL AND value_str IS NULL AND value_bool IS NULL AND value_list IS NULL)
        OR (value_type = 'str'  AND value_int IS NULL AND value_real IS NULL AND value_str IS NOT NULL AND value_bool IS NULL AND value_list IS NULL)
        OR (value_type = 'bool' AND value_int IS NULL AND value_real IS NULL AND value_str IS NULL AND value_bool IS NOT NULL AND value_list IS NULL)
        OR (value_type = 'list' AND value_int IS NULL AND value_real IS NULL AND value_str IS NULL AND value_bool IS NULL AND value_list IS NOT NULL)
    )
);
COMMENT ON TABLE constraint_constant IS 'CONST111 — константы (коэффициенты и пороги) функций ограничений';
COMMENT ON COLUMN constraint_constant.value_list IS 'список значений для оператора in';

CREATE TABLE IF NOT EXISTS constraint_argument (
    id SERIAL PRIMARY KEY,
    function_id INTEGER NOT NULL REFERENCES constraint_function(id) ON DELETE CASCADE,
    position_no INTEGER NOT NULL,
    path TEXT NOT NULL,
    argument_kind TEXT NOT NULL CHECK (argument_kind IN ('param', 'slot_param', 'arg', 'const', 'call', 'total_weight')),
    param_key TEXT,
    slot_key TEXT,
    parameter_definition_id INTEGER REFERENCES parameter_definition(id) ON DELETE SET NULL,
    called_function_id INTEGER REFERENCES configuration_function(id) ON DELETE SET NULL,
    constant_id INTEGER REFERENCES constraint_constant(id) ON DELETE CASCADE,
    UNIQUE (function_id, path)
);
COMMENT ON TABLE constraint_argument IS 'ARG_FUN1 — аргументы функций ограничений: параметры изделия, параметры компонентов, формальные аргументы, константы и вложенные вызовы';
COMMENT ON COLUMN constraint_argument.path IS 'путь операнда в выражении: пусто — корень, args[i] — i-й аргумент оператора';
COMMENT ON COLUMN constraint_argument.argument_kind IS 'param — параметр шаблона, slot_param — параметр выбранного компонента, arg — формальный аргумент функции, const — константа, call — вложенный вызов, total_weight — вес сборки';
CREATE INDEX IF NOT EXISTS constraint_argument_function_idx ON constraint_argument(function_id, position_no);

-- Разбор выражения на аргументы (обход дерева op/call)
CREATE OR REPLACE FUNCTION collect_constraint_arguments(p_function_id INTEGER, p_expression JSONB, p_path TEXT)
RETURNS VOID LANGUAGE plpgsql AS $$
DECLARE
    v_value JSONB;
    v_text TEXT;
    v_kind TEXT;
    v_constant_id INTEGER;
    v_param_id INTEGER;
    v_called_id INTEGER;
    v_position INTEGER;
    v_index INTEGER;
BEGIN
    IF p_expression IS NULL OR jsonb_typeof(p_expression) <> 'object' THEN
        RETURN;
    END IF;

    v_kind := CASE
        WHEN p_expression ? 'param' THEN 'param'
        WHEN p_expression ? 'slot_param' THEN 'slot_param'
        WHEN p_expression ? 'arg' THEN 'arg'
        WHEN p_expression ? 'const' THEN 'const'
        WHEN p_expression ? 'total_weight' THEN 'total_weight'
        WHEN p_expression ? 'call' THEN 'call'
    END;

    -- оператор: аргументы вложены, собственной строки аргумента нет
    IF v_kind IS NULL THEN
        IF jsonb_typeof(p_expression->'args') = 'array' THEN
            FOR v_index IN 0 .. jsonb_array_length(p_expression->'args') - 1 LOOP
                PERFORM collect_constraint_arguments(p_function_id, p_expression->'args'->v_index,
                                                     (CASE WHEN p_path = '' THEN '' ELSE p_path || '.' END) || 'args[' || v_index || ']');
            END LOOP;
        END IF;
        RETURN;
    END IF;

    IF v_kind = 'const' THEN
        v_value := p_expression->'const';
        CASE jsonb_typeof(v_value)
            WHEN 'number' THEN
                v_text := v_value #>> '{}';
                IF v_text ~ '^-?[0-9]+$' THEN
                    INSERT INTO constraint_constant (function_id, value_type, value_int)
                    VALUES (p_function_id, 'int', v_text::INTEGER) RETURNING id INTO v_constant_id;
                ELSE
                    INSERT INTO constraint_constant (function_id, value_type, value_real)
                    VALUES (p_function_id, 'real', v_text::NUMERIC) RETURNING id INTO v_constant_id;
                END IF;
            WHEN 'string' THEN
                INSERT INTO constraint_constant (function_id, value_type, value_str)
                VALUES (p_function_id, 'str', v_value #>> '{}') RETURNING id INTO v_constant_id;
            WHEN 'boolean' THEN
                INSERT INTO constraint_constant (function_id, value_type, value_bool)
                VALUES (p_function_id, 'bool', (v_value #>> '{}')::BOOLEAN) RETURNING id INTO v_constant_id;
            WHEN 'array' THEN
                INSERT INTO constraint_constant (function_id, value_type, value_list)
                VALUES (p_function_id, 'list', v_value) RETURNING id INTO v_constant_id;
            ELSE
                RAISE EXCEPTION 'Неподдерживаемая константа в правиле: %', v_value;
        END CASE;
    ELSIF v_kind = 'slot_param' THEN
        v_param_id := (SELECT id FROM parameter_definition
                       WHERE id = (p_expression->'slot_param'->>'param_id')::INTEGER);
    ELSIF v_kind = 'call' THEN
        v_called_id := (SELECT id FROM configuration_function
                        WHERE id = (p_expression->>'call')::INTEGER);
    END IF;

    SELECT COALESCE(MAX(position_no), 0) + 1 INTO v_position
    FROM constraint_argument WHERE function_id = p_function_id;

    INSERT INTO constraint_argument (function_id, position_no, path, argument_kind, param_key,
                                     slot_key, parameter_definition_id, called_function_id, constant_id)
    VALUES (p_function_id, v_position, p_path, v_kind,
            CASE WHEN v_kind IN ('param', 'arg') THEN p_expression->>v_kind END,
            CASE WHEN v_kind = 'slot_param' THEN p_expression->'slot_param'->>'slot' END,
            v_param_id, v_called_id, v_constant_id);

    IF v_kind = 'call' AND jsonb_typeof(p_expression->'args') = 'array' THEN
        FOR v_index IN 0 .. jsonb_array_length(p_expression->'args') - 1 LOOP
            PERFORM collect_constraint_arguments(p_function_id, p_expression->'args'->v_index,
                                                 (CASE WHEN p_path = '' THEN '' ELSE p_path || '.' END) || 'args[' || v_index || ']');
        END LOOP;
    END IF;
END;
$$;

-- Пересборка нормализованного представления одного правила/функции
CREATE OR REPLACE FUNCTION sync_constraint_definition(p_source TEXT, p_source_id INTEGER)
RETURNS VOID LANGUAGE plpgsql AS $$
DECLARE
    v_name TEXT;
    v_expression JSONB;
    v_product_id INTEGER;
    v_return_type TEXT;
    v_description TEXT;
    v_function_id INTEGER;
BEGIN
    IF p_source = 'rule' THEN
        SELECT r.name, r.expression, r.product_id, 'boolean', COALESCE(r.description, '')
        INTO v_name, v_expression, v_product_id, v_return_type, v_description
        FROM configuration_rule r WHERE r.id = p_source_id;
    ELSIF p_source = 'default_rule' THEN
        SELECT d.name, d.expression, NULL, 'boolean', COALESCE(d.description, '')
        INTO v_name, v_expression, v_product_id, v_return_type, v_description
        FROM configuration_default_rule d WHERE d.id = p_source_id;
    ELSIF p_source = 'function' THEN
        SELECT f.name, f.expression, NULL, f.return_type, ''
        INTO v_name, v_expression, v_product_id, v_return_type, v_description
        FROM configuration_function f WHERE f.id = p_source_id;
    ELSE
        RAISE EXCEPTION 'Неизвестный источник функции ограничений: %', p_source;
    END IF;

    IF v_expression IS NULL THEN
        RETURN;  -- исходная запись уже удалена
    END IF;

    INSERT INTO constraint_function (source, source_id, product_id, name, return_type, description)
    VALUES (p_source, p_source_id, v_product_id, v_name, v_return_type, v_description)
    ON CONFLICT (source, source_id) DO UPDATE
        SET product_id = EXCLUDED.product_id,
            name = EXCLUDED.name,
            return_type = EXCLUDED.return_type,
            description = EXCLUDED.description
    RETURNING id INTO v_function_id;

    DELETE FROM constraint_argument WHERE function_id = v_function_id;
    DELETE FROM constraint_constant WHERE function_id = v_function_id;
    PERFORM collect_constraint_arguments(v_function_id, v_expression, '');
END;
$$;

CREATE OR REPLACE FUNCTION sync_constraint_definition_trigger()
RETURNS TRIGGER LANGUAGE plpgsql AS $$
DECLARE
    v_source TEXT;
BEGIN
    v_source := CASE TG_TABLE_NAME
        WHEN 'configuration_rule' THEN 'rule'
        WHEN 'configuration_default_rule' THEN 'default_rule'
        WHEN 'configuration_function' THEN 'function'
    END;
    IF TG_OP = 'DELETE' THEN
        DELETE FROM constraint_function WHERE source = v_source AND source_id = OLD.id;
        RETURN OLD;
    END IF;
    PERFORM sync_constraint_definition(v_source, NEW.id);
    RETURN NEW;
END;
$$;

-- Нормализация уже существующих правил и функций
SELECT sync_constraint_definition('function', id) FROM configuration_function;
SELECT sync_constraint_definition('default_rule', id) FROM configuration_default_rule;
SELECT sync_constraint_definition('rule', id) FROM configuration_rule;

DROP TRIGGER IF EXISTS trg_sync_constraint_rule ON configuration_rule;
CREATE TRIGGER trg_sync_constraint_rule
    AFTER INSERT OR UPDATE OR DELETE ON configuration_rule
    FOR EACH ROW EXECUTE FUNCTION sync_constraint_definition_trigger();

DROP TRIGGER IF EXISTS trg_sync_constraint_default_rule ON configuration_default_rule;
CREATE TRIGGER trg_sync_constraint_default_rule
    AFTER INSERT OR UPDATE OR DELETE ON configuration_default_rule
    FOR EACH ROW EXECUTE FUNCTION sync_constraint_definition_trigger();

DROP TRIGGER IF EXISTS trg_sync_constraint_function ON configuration_function;
CREATE TRIGGER trg_sync_constraint_function
    AFTER INSERT OR UPDATE OR DELETE ON configuration_function
    FOR EACH ROW EXECUTE FUNCTION sync_constraint_definition_trigger();
-- CONFIGURATION_V17_END

-- CONFIGURATION_V18_BEGIN
-- Синхронизируем счётчики id перед копированием строк в таблицы характеристик/параметров
SELECT setval(pg_get_serial_sequence('product_attribute_value', 'id'),
              COALESCE((SELECT MAX(id) FROM product_attribute_value), 1), true);
SELECT setval(pg_get_serial_sequence('product_parameter_value', 'id'),
              COALESCE((SELECT MAX(id) FROM product_parameter_value), 1), true);

-- «Структура» переносится с класса «Варёные» на корень «Колбасное изделие»:
-- так перечисление наследуется всеми ветками классификатора колбасных изделий,
-- включая «Цельномышечные» → «Карбонат».
UPDATE enum_definition
SET classifier_node_id = (SELECT id FROM classifier_node WHERE name = 'Колбасное изделие')
WHERE description = 'Структура'
  AND EXISTS (SELECT 1 FROM classifier_node WHERE name = 'Колбасное изделие')
  AND classifier_node_id <> (SELECT id FROM classifier_node WHERE name = 'Колбасное изделие');

-- CREATE_MODIFICATION теперь копирует и характеристики/значения параметров базового изделия.
CREATE OR REPLACE FUNCTION create_modification(p_id_base INTEGER, p_name VARCHAR, p_designation VARCHAR DEFAULT NULL)
RETURNS INTEGER AS $$
DECLARE
    v_base  product%ROWTYPE;
    v_id    INTEGER;
BEGIN
    SELECT * INTO v_base FROM product WHERE id = p_id_base;

    IF NOT FOUND THEN
        RAISE EXCEPTION 'Нет базового изделия %', p_id_base;
    END IF;

    INSERT INTO product (classifier_node_id, sku, name, price, supplier, weight_gram,
                         designation, product_type_code, unit_id, base_product_id)
    VALUES (v_base.classifier_node_id, NULL, p_name, v_base.price, v_base.supplier, v_base.weight_gram,
            p_designation, v_base.product_type_code, v_base.unit_id, p_id_base)
    RETURNING id INTO v_id;

    PERFORM register_change(v_id, format('Создана модификация изделия %s «%s»', p_id_base, v_base.name));

    INSERT INTO bom_item (parent_product_id, component_id, position_no, quantity, per_quantity, unit_id, is_base)
    SELECT v_id, e.component_id, e.position_no, e.quantity, e.per_quantity, e.unit_id, TRUE
    FROM bom_effective(p_id_base) e;

    -- Характеристики (перечисления) базового изделия наследуются модификацией
    INSERT INTO product_attribute_value (product_id, enum_value_id)
    SELECT v_id, pav.enum_value_id
    FROM product_attribute_value pav
    WHERE pav.product_id = p_id_base;

    -- Значения параметров базового изделия тоже копируются как начальные
    INSERT INTO product_parameter_value (product_id, parameter_definition_id,
                                         value_str, value_int, value_real, value_enum_id)
    SELECT v_id, ppv.parameter_definition_id,
           ppv.value_str, ppv.value_int, ppv.value_real, ppv.value_enum_id
    FROM product_parameter_value ppv
    WHERE ppv.product_id = p_id_base;

    RETURN v_id;
END;
$$ LANGUAGE plpgsql;

-- Уже созданные модификации догоняем: копируем характеристики и параметры базовых изделий.
INSERT INTO product_attribute_value (product_id, enum_value_id)
SELECT m.id, pav.enum_value_id
FROM product m
JOIN product_attribute_value pav ON pav.product_id = m.base_product_id
WHERE m.base_product_id IS NOT NULL
  AND NOT EXISTS (
      SELECT 1 FROM product_attribute_value x
      WHERE x.product_id = m.id AND x.enum_value_id = pav.enum_value_id
  );

INSERT INTO product_parameter_value (product_id, parameter_definition_id,
                                     value_str, value_int, value_real, value_enum_id)
SELECT m.id, ppv.parameter_definition_id,
       ppv.value_str, ppv.value_int, ppv.value_real, ppv.value_enum_id
FROM product m
JOIN product_parameter_value ppv ON ppv.product_id = m.base_product_id
WHERE m.base_product_id IS NOT NULL
  AND NOT EXISTS (
      SELECT 1 FROM product_parameter_value x
      WHERE x.product_id = m.id AND x.parameter_definition_id = ppv.parameter_definition_id
  );
-- CONFIGURATION_V18_END

-- ORDERS_V19_BEGIN
-- Статус заказа: new — новый, in_progress — подтверждён и в процессе
ALTER TABLE customer_order ADD COLUMN IF NOT EXISTS status TEXT NOT NULL DEFAULT 'new';
ALTER TABLE customer_order DROP CONSTRAINT IF EXISTS customer_order_status_check;
ALTER TABLE customer_order ADD CONSTRAINT customer_order_status_check
    CHECK (status IN ('new', 'in_progress'));
-- ORDERS_V19_END

-- ORDERS_V20_BEGIN
-- Владелец заказа (обычный пользователь видит только свои заказы)
ALTER TABLE customer_order ADD COLUMN IF NOT EXISTS user_id INTEGER;
CREATE INDEX IF NOT EXISTS customer_order_user_id_idx ON customer_order(user_id);
-- ORDERS_V20_END


-- Отметка для bootstrap: все объекты и начальные данные уже загружены.
CREATE TABLE schema_version (
    version INTEGER NOT NULL
);

INSERT INTO schema_version (version) VALUES (20);