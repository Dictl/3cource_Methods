// Вкладка «Каталог»: дерево категорий, товары, карточка товара

var nodesData = [];           // все вершины дерева (с полем level)
var selectedCategoryId = null;
var expandedNodeIds = {};
var currentProductId = null;     // id открытой карточки товара (вместо списка)
var productClassNodeId = null;   // класс открытого товара (куда вернуться, если список ещё не открыт)
var productsForKit = null;       // все изделия для выбора позиций спецификации набора

var treeContainer = document.getElementById('treeContainer');
var contentContainer = document.getElementById('contentContainer');
var productCard = document.getElementById('productCard');

var overlay = document.getElementById('overlay');
var modal = document.getElementById('modal');
var moveModal = document.getElementById('moveModal');
var productSearchPanel = document.getElementById('productSearchPanel');
var productSearchCategory = document.getElementById('productSearchCategory');
var productSearchFilters = document.getElementById('productSearchFilters');

var addForm = document.getElementById('addForm');
var moveForm = document.getElementById('moveForm');

var parentSelect = document.getElementById('parent_id');
var moveNodeSelect = document.getElementById('move_node_id');
var newParentSelect = document.getElementById('new_parent_id');
var targetPositionSelect = document.getElementById('target_position');
var baseUnitSelect = document.getElementById('base_unit_id');
var unitsData = [];

// ---------- Дерево ----------

function loadTree() {
    window.__treeLoadStarted = true;
    treeContainer.innerHTML = '<p class="muted">Загрузка...</p>';
    return apiRequest('/api/tree/')
        .then(function (data) {
            nodesData = data || [];
            expandedNodeIds = {};
            renderTree();
            fillNodeSelects();
        })
        .catch(function (err) {
            treeContainer.innerHTML = '<p class="error">Ошибка загрузки дерева: ' + escapeHtml(err.message) + '</p>';
        });
}

function loadBaseUnits() {
    return apiRequest('/api/units/').then(function (units) {

        // Сохраняем полученные единицы измерения
        unitsData = units || [];

        // Список единиц для категорий
        baseUnitSelect.innerHTML =
            '<option value="">— Не выбрана —</option>';

        // Список единиц для товаров
        var productUnitSelect =
            document.getElementById('product_unit_id');

        productUnitSelect.innerHTML =
            '<option value="">— Выберите единицу —</option>';

        unitsData.forEach(function (unit) {

            var title = escapeHtml(unit.symbol + ' — ' + unit.name);

            // Заполняем селект категорий
            baseUnitSelect.innerHTML +=
                '<option value="' + unit.id + '">' +
                title +
                '</option>';

            // Заполняем селект товаров
            productUnitSelect.innerHTML +=
                '<option value="' + unit.id + '">' +
                title +
                '</option>';
        });

        // Повторно применяем настройки товара,
        // если категория и режим уже выбраны
        if (
            (document.getElementById('type_product').checked ||
                document.getElementById('type_kit').checked) &&
            parentSelect.value
        ) {
            applyProductDefaults(Number(parentSelect.value));
            toggleProductFields();
        }
    });
}
// Найти ID единицы измерения по символу
function findUnitIdBySymbol(symbol) {

    var unit = unitsData.find(function (u) {
        return u.symbol === symbol;
    });

    return unit ? unit.id : '';
}


// Найти символ единицы измерения по ID
function getUnitSymbol(unitId) {

    var unit = unitsData.find(function (u) {
        return String(u.id) === String(unitId);
    });

    return unit ? unit.symbol : '';
}

function renderTree() {
    if (!nodesData.length) {
        treeContainer.innerHTML = '<p class="muted">Дерево пустое</p>';
        return;
    }

    var html = '<ul class="tree">';
    nodesData.forEach(function (n) {
        if (!isNodeVisible(n)) return;
        var cls = ' class="tree-level-' + Math.min(n.level, 4)
            + (n.id === selectedCategoryId ? ' selected' : '') + '"';
        var children = hasChildren(n.id);
        var expanded = Boolean(expandedNodeIds[n.id]);
        html += '<li' + cls + ' style="padding-left:' + (n.level * 20) + 'px">'
            + (children
                ? '<button type="button" class="tree-toggle" data-id="' + n.id + '" aria-label="' + (expanded ? 'Свернуть' : 'Развернуть') + '">'
                    + (expanded ? '&#9662;' : '&#9656;') + '</button> '
                : '<span class="tree-leaf">&#8226;</span> ')
            + '<a href="#" class="node-link" data-id="' + n.id + '">' + escapeHtml(n.name) + '</a>'
            + '<span class="node-buttons">'
            + '<button type="button" class="small danger delete-category-btn" data-id="' + n.id + '" title="Удалить">&#10005;</button>'
            + '</span>'
            + '</li>';
    });
    html += '</ul>';
    treeContainer.innerHTML = html;
}

function isNodeVisible(node) {
    var parentId = node.parent_id;
    while (parentId !== null && parentId !== undefined) {
        if (!expandedNodeIds[parentId]) return false;
        var parent = getNodeById(parentId);
        if (!parent) return false;
        parentId = parent.parent_id;
    }
    return true;
}

function hasChildren(nodeId) {
    for (var i = 0; i < nodesData.length; i++) {
        if (nodesData[i].parent_id === nodeId) return true;
    }
    return false;
}

function getNodeById(nodeId) {
    for (var i = 0; i < nodesData.length; i++) {
        if (nodesData[i].id === nodeId) return nodesData[i];
    }
    return null;
}

// Получить всех родителей выбранной категории
function getNodeAncestors(node) {

    var ancestors = [];
    var parentId = node.parent_id;

    while (parentId !== null && parentId !== undefined) {

        var parent = getNodeById(Number(parentId));

        if (!parent) break;

        ancestors.push(parent);

        parentId = parent.parent_id;
    }

    return ancestors;
}

// ID корневой категории «Сырьё и материалы»
var RESOURCE_ROOT_ID = 21;


// Автоматическая настройка товара по выбранной категории
function applyProductDefaults(catId) {

    catId = Number(catId);

    var node = getNodeById(catId);

    if (!node) return;

    // Получаем всех родителей выбранной категории
    var ancestors = getNodeAncestors(node);

    // Проверяем принадлежность к ветке «Сырьё и материалы»
    var inResourceBranch =
        catId === RESOURCE_ROOT_ID ||
        ancestors.some(function (a) {
            return Number(a.id) === RESOURCE_ROOT_ID;
        });

    var typeSel = document.getElementById('product_type');
    var unitSel = document.getElementById('product_unit_id');
    var weightInput = document.getElementById('weight_gram');


    // ---------- 1. Определяем тип изделия ----------

    if (inResourceBranch) {

        // Оболочка и упаковка (24) — покупное изделие
        var inPackagingBranch =
            catId === 24 ||
            ancestors.some(function (a) {
                return Number(a.id) === 24;
            });

        typeSel.value = inPackagingBranch
            ? 'purchased'
            : 'material';

    } else if (
        catId === 25 ||
        ancestors.some(function (a) {
            return Number(a.id) === 25;
        })
    ) {

        // Полуфабрикаты
        typeSel.value = 'part';

    } else if (
        catId === 26 ||
        ancestors.some(function (a) {
            return Number(a.id) === 26;
        })
    ) {

        // Наборы
        typeSel.value = 'kit';

    } else {

        // Все остальные категории
        typeSel.value = 'part';
    }


    // ---------- 2. Определяем единицу измерения ----------

    // Берём базовую единицу выбранной категории.
    // Если она не задана — выбираем штуки.

    var baseUnitId = node.base_unit_id ||
        findUnitIdBySymbol('шт');

    unitSel.value = baseUnitId
        ? String(baseUnitId)
        : '';


    // ---------- 3. Автоматически заполняем вес ----------

    // Для сырья с базовой единицей «кг»
    // автоматически ставим 1000 граммов,
    // но только если пользователь ещё не ввёл вес.

    if (
        inResourceBranch &&
        getUnitSymbol(baseUnitId) === 'кг' &&
        !weightInput.value
    ) {
        weightInput.value = 1000;
    }
}

function getDescendantsIds(rootId) {
    var result = [];
    var stack = [rootId];
    while (stack.length) {
        var current = stack.pop();
        nodesData.forEach(function (n) {
            if (n.parent_id === current) {
                result.push(n.id);
                stack.push(n.id);
            }
        });
    }
    return result;
}

// ---------- Содержимое категории ----------

function loadCategory(categoryId) {
    selectedCategoryId = categoryId;
    currentProductId = null;
    productClassNodeId = null;
    productCard.innerHTML = '';
    productCard.hidden = true;
    contentContainer.hidden = false;
    if (location.hash.indexOf('#product/') === 0) {
        try {
            history.replaceState(null, '', location.pathname + location.search + '#catalog');
        } catch (e) {}
    }
    clearMessage();
    renderTree();

    return apiRequest('/api/categories/' + categoryId + '/products/')
        .then(renderCategory)
        .catch(function (err) {
            showMessage(err.message, 'error');
        });
}

function renderCategory(data) {
    var category = data.category;

    var html = '<h2>' + escapeHtml(category.name) + '</h2>'
        + '<div class="form-row">'
        + '<span class="muted">Найти:</span>'
        + '<button type="button" class="search-btn" data-type="children">Все подкатегории</button>'
        + '<button type="button" class="search-btn" data-type="parents">Все родители</button>'
        + '<button type="button" class="search-btn" data-type="terminals">Конечные категории</button>'
        + '</div>'
        + '<div id="searchResult"></div>'
        + '<h3>Товары (' + data.products.length + ')</h3>'
        + '<p class="hint">Показаны товары этой категории и всех её подкатегорий. Нажмите на строку, чтобы открыть карточку.</p>';

    if (!data.products.length) {
        html += '<p class="muted">В этой категории нет товаров</p>';
    } else {
        html += '<div class="table-wrap"><table><thead><tr>'
            + '<th>Название</th><th>Обозначение</th><th>Тип</th><th>Цена, руб</th><th>Поставщик</th><th>Вес, г</th><th class="action-cell"></th>'
            + '</tr></thead><tbody>';
        data.products.forEach(function (p) {
            html += '<tr class="clickable product-row" data-id="' + p.id + '">'
                + '<td>' + escapeHtml(p.name) + '</td>'
                + '<td>' + escapeHtml(p.designation || '—') + '</td>'
                + '<td>' + productTypeName(p.product_type) + '</td>'
                + '<td class="num">' + formatNumber(p.price) + '</td>'
                + '<td>' + escapeHtml(p.supplier) + '</td>'
                + '<td class="num">' + formatNumber(p.weight_gram) + '</td>'
                + '<td class="action-cell"><button type="button" class="small danger delete-product-btn" data-id="' + p.id
                + '" data-name="' + escapeHtml(p.name) + '" title="Удалить">&#10005;</button></td>'
                + '</tr>';
        });
        html += '</tbody></table></div>';
    }

    contentContainer.innerHTML = html;
}

// Поиск и фильтры должны быть доступны обработчикам страницы, а не только
// локальной функции renderCategory.
function renderCategorySearch(data, type) {
    var key = type === 'children' ? 'children' : type === 'parents' ? 'parents' : 'terminal_nodes';
    var items = data[key] || [];
    var title = type === 'children' ? 'Потомки' : type === 'parents' ? 'Родители' : 'Терминальные классы';
    var html = '<h2>' + escapeHtml(data.category.name) + ': ' + title + '</h2>';
    if (!items.length) {
        html += '<p class="muted">Ничего не найдено</p>';
    } else {
        html += '<ul>';
        items.forEach(function (item) {
            html += '<li><a href="#" class="node-link" data-id="' + item.id + '">' + escapeHtml(item.name) + '</a></li>';
        });
        html += '</ul>';
    }
    contentContainer.innerHTML = html;
}

function loadProductSearchCategories() {
    var html = '<option value="">Все классы</option>';
    nodesData.forEach(function (n) {
        html += '<option value="' + n.id + '">' + escapeHtml(n.name) + '</option>';
    });
    productSearchCategory.innerHTML = html;
}

function loadProductSearchParameters() {
    var categoryId = productSearchCategory.value;
    productSearchFilters.innerHTML = '';
    if (!categoryId) return Promise.resolve();
    return apiRequest('/api/parameters/for-category/' + categoryId + '/').then(function (params) {
        params.forEach(function (p) {
            var input;
            if (p.value_type === 'enum') {
                input = '<select class="filter-value"><option value="">Любое значение</option>'
                    + (p.enum_values || []).map(function (v) {
                        var value = v.value_str !== null ? v.value_str
                            : formatNumber(v.value_int !== null ? v.value_int : v.value_real);
                        return '<option value="' + v.id + '">' + escapeHtml(value) + '</option>';
                    }).join('') + '</select>';
            } else if (p.value_type === 'str') {
                var allowedValues = p.allowed_values || [];
                input = allowedValues.length
                    ? '<select class="filter-value"><option value="">Любое значение</option>'
                        + allowedValues.map(function (value) {
                            return '<option value="' + escapeHtml(value) + '">' + escapeHtml(value) + '</option>';
                        }).join('') + '</select>'
                    : '<input type="text" class="filter-value" placeholder="Любое значение">';
            } else {
                var minValue = p.min_value !== null && p.min_value !== undefined ? p.min_value : 0;
                var maxAttribute = p.max_value !== null && p.max_value !== undefined
                    ? ' max="' + p.max_value + '"' : '';
                input = '<span class="range-fields">'
                    + '<input type="number" class="filter-min" placeholder="от" min="' + minValue
                        + '"' + maxAttribute + ' step="' + (p.value_type === 'int' ? '1' : 'any') + '">'
                    + '<input type="number" class="filter-max" placeholder="до" min="' + minValue
                        + '"' + maxAttribute + ' step="' + (p.value_type === 'int' ? '1' : 'any') + '">'
                    + '</span>';
            }
            productSearchFilters.innerHTML += '<div class="form-row parameter-filter" data-id="' + p.id
                + '" data-type="' + p.value_type + '">'
                + '<label>' + escapeHtml(p.name) + '</label>' + input
                + (p.unit_symbol ? '<span class="parameter-unit">' + escapeHtml(p.unit_symbol) + '</span>' : '')
                + '</div>';
        });
    });
}

function renderProductSearchResults(products) {
    var html = '<h2>Результаты поиска</h2>'
        + '<h3>Товары (' + products.length + ')</h3>'
        + '<p class="hint">Нажмите на строку, чтобы открыть карточку изделия.</p>';

    if (!products.length) {
        html += '<p class="muted">Изделия не найдены</p>';
    } else {
        html += '<div class="table-wrap"><table><thead><tr>'
            + '<th>Название</th><th>Обозначение</th><th>Тип</th><th>Цена, руб</th><th>Поставщик</th><th>Вес, г</th><th class="action-cell"></th>'
            + '</tr></thead><tbody>';
        products.forEach(function (p) {
            html += '<tr class="clickable product-row" data-id="' + p.id + '">'
                + '<td>' + escapeHtml(p.name) + '</td>'
                + '<td>' + escapeHtml(p.designation || '—') + '</td>'
                + '<td>' + productTypeName(p.product_type) + '</td>'
                + '<td class="num">' + formatNumber(p.price) + '</td>'
                + '<td>' + escapeHtml(p.supplier) + '</td>'
                + '<td class="num">' + formatNumber(p.weight_gram) + '</td>'
                + '<td class="action-cell"><button type="button" class="small danger delete-product-btn" data-id="' + p.id
                + '" data-name="' + escapeHtml(p.name) + '" title="Удалить">&#10005;</button></td>'
                + '</tr>';
        });
        html += '</tbody></table></div>';
    }

    contentContainer.innerHTML = html;
}

// Поиск родителей / потомков / конечных категорий
function runSearch(type) {
    var titles = {
        children: 'Все подкатегории',
        parents: 'Все родители (от ближнего к корню)',
        terminals: 'Конечные категории (без подкатегорий)'
    };
    var listKey = { children: 'children', parents: 'parents', terminals: 'terminal_nodes' };

    apiRequest('/api/categories/' + selectedCategoryId + '/' + type + '/')
        .then(function (data) {
            var items = data[listKey[type]] || [];
            var html = '<div class="info"><b>' + titles[type] + ':</b> ';
            if (!items.length) {
                html += '<span class="muted">ничего не найдено</span>';
            } else {
                html += items.map(function (n) {
                    return '<a href="#" class="node-link" data-id="' + n.id + '">' + escapeHtml(n.name) + '</a>';
                }).join(', ');
            }
            html += '</div>';
            document.getElementById('searchResult').innerHTML = html;
        })
        .catch(function (err) {
            showMessage(err.message, 'error');
        });
}

// ---------- Карточка товара ----------

function openProductFromList(productId) {
    var target = 'product/' + productId;
    if (location.hash.replace('#', '') === target) {
        loadProductCard(productId);
    } else {
        location.hash = target;
    }
}

// Возврат от карточки к списку товаров категории
function closeProductCard() {
    var classId = productClassNodeId;
    currentProductId = null;
    productClassNodeId = null;
    productCard.innerHTML = '';
    productCard.hidden = true;
    contentContainer.hidden = false;
    if (!selectedCategoryId && classId) {
        loadCategory(classId);
    }
}

function loadProductCard(productId) {
    apiRequest('/api/products/' + productId + '/')
        .then(function (product) {
            return Promise.all([
                apiRequest('/api/products/for-category/' + product.classifier_node_id + '/with-params/'),
                apiRequest('/api/parameters/for-category/' + product.classifier_node_id + '/'),
                apiRequest('/api/enums/for-class-tree/' + product.classifier_node_id + '/'),
                apiRequest('/api/units/')
            ]).then(function (results) {
                var items = results[0];
                var available = results[1] || [];
                var availableEnums = results[2] || [];
                var availableUnits = results[3] || [];
                var extra = null;
                for (var i = 0; i < items.length; i++) {
                    if (items[i].product.id === product.id) extra = items[i];
                }
                renderProductCard(product, extra || { parameters: [], attributes: [] }, available, availableEnums, availableUnits);
            });
        })
        .catch(function (err) {
            showMessage(err.message, 'error');
        });
}

function isStaff() {
    if (typeof isSuperuser === 'function') return isSuperuser();
    return document.body.classList.contains('superuser');
}

// Не-администратору сервер изменения запрещает — не показываем ему кнопки
function staffOnly(html) {
    return isStaff() ? html : '';
}

function formatEnumValue(v) {
    if (v.value_str !== null && v.value_str !== undefined && v.value_str !== '') return escapeHtml(v.value_str);
    if (v.value_int !== null && v.value_int !== undefined) return formatNumber(v.value_int);
    if (v.value_real !== null && v.value_real !== undefined) return formatNumber(v.value_real);
    return '—';
}

function parameterInputHtml(param, current) {
    var type = param.value_type;
    if (type === 'enum') {
        return '<select name="value">' + (param.enum_values || []).map(function (v) {
            return '<option value="' + v.id + '"'
                + (current !== null && String(current) === String(v.id) ? ' selected' : '') + '>'
                + formatEnumValue(v) + '</option>';
        }).join('') + '</select>';
    }
    if (type === 'int' || type === 'real') {
        var step = type === 'int' ? '1' : '0.01';
        var numberValue = current === null || current === undefined ? '' : current;
        var hasRange = param.max_value !== null && param.max_value !== undefined;
        var minAttr = hasRange ? param.min_value : 0;
        var maxAttr = hasRange ? ' max="' + param.max_value + '"' : '';
        return '<input name="value" type="number" min="' + minAttr + '"' + maxAttr
            + ' step="' + step + '" value="' + escapeHtml(numberValue) + '">';
    }
    return '<input name="value" value="' + escapeHtml(current === null || current === undefined ? '' : current) + '">';
}

// Раскладывает элементы по param_group; «Прочее» — всегда последней.
function groupParametersByName(items, getGroup) {
    var groups = {}, order = [];
    items.forEach(function (item) {
        var name = (getGroup(item) || '').trim() || 'Прочее';
        if (!groups[name]) { groups[name] = []; order.push(name); }
        groups[name].push(item);
    });
    order.sort(function (a, b) {
        if (a === 'Прочее') return 1;
        if (b === 'Прочее') return -1;
        return a.localeCompare(b, 'ru');
    });
    return order.map(function (name) { return { name: name, items: groups[name] }; });
}

// Опции select с группировкой по param_group и подсказкой диапазона.
function parameterGroupedOptions(items) {
    return groupParametersByName(items, function (p) { return p.param_group; }).map(function (group) {
        return '<optgroup label="' + escapeHtml(group.name) + '">'
            + group.items.map(function (p) {
                var range = (p.max_value !== null && p.max_value !== undefined)
                    ? ' data-min="' + p.min_value + '" data-max="' + p.max_value + '"'
                    : '';
                return '<option value="' + p.id + '" data-type="' + p.value_type + '" data-enum-values="'
                    + escapeHtml(JSON.stringify(p.enum_values || [])) + '"' + range + '>'
                    + escapeHtml(p.name) + (p.is_required ? ' *' : '') + '</option>';
            }).join('')
            + '</optgroup>';
    }).join('');
}

function parameterCurrentValue(p) {
    if (p.parameter_definition.value_type === 'enum') return p.value_enum_id;
    if (p.value_str !== null && p.value_str !== undefined) return p.value_str;
    if (p.value_int !== null && p.value_int !== undefined) return p.value_int;
    if (p.value_real !== null && p.value_real !== undefined) return p.value_real;
    return null;
}

function renderProductCard(product, extra, availableParameters, availableEnums, availableUnits) {
    var usedParameterIds = {};
    (extra.parameters || []).forEach(function (p) { usedParameterIds[p.parameter_definition.id] = true; });
    var missingParameters = (availableParameters || []).filter(function (p) {
        return !usedParameterIds[p.id];
    });

    var html = '<h2>' + escapeHtml(product.name) + '</h2>'
        + '<dl class="props">'
        + '<dt>id</dt><dd>' + product.id + '</dd>'
        + '<dt>Обозначение</dt><dd>' + escapeHtml(product.designation || '—') + '</dd>'
        + '<dt>Тип</dt><dd>' + productTypeName(product.product_type) + '</dd>'
        + '<dt>SKU</dt><dd>' + escapeHtml(product.sku || '—') + '</dd>'
        + '<dt>Цена</dt><dd>' + formatNumber(product.price) + ' руб</dd>'
        + '<dt>Поставщик</dt><dd>' + escapeHtml(product.supplier) + '</dd>'
        + '<dt>Вес</dt><dd>' + formatNumber(product.weight_gram) + ' г</dd>';
    if (product.base_product_id) {
        var baseProductName = product.base_product_name || 'базовое изделие';
        html += '<dt>Модификация от</dt><dd><a href="#" class="open-product" data-id="' + product.base_product_id
            + '">' + escapeHtml(baseProductName) + '</a></dd>';
    }
    html += '</dl>';
    if (isStaff()) {
        html += '<h3>Редактирование изделия</h3>'
            + '<form id="productEditForm" class="form-row" data-id="' + product.id + '">'
            + '<label>Название <input name="name" value="' + escapeHtml(product.name) + '" required></label>'
            + '<label>Обозначение <input name="designation" value="' + escapeHtml(product.designation || '') + '"></label>'
            + '<label>SKU <input name="sku" value="' + escapeHtml(product.sku || '') + '"></label>'
            + '<label>Цена <input name="price" type="number" min="0" value="' + product.price + '"></label>'
            + '<label>Поставщик <input name="supplier" value="' + escapeHtml(product.supplier || '') + '"></label>'
            + '<label>Вес, г <input name="weight_gram" type="number" min="0" value="' + product.weight_gram + '"></label>'
            + '<button type="submit">Сохранить изделие</button></form>';
    }

    var canHaveBom = ['part', 'assembly', 'kit', 'complex'].indexOf(product.product_type) !== -1;
    html += '<p class="refs-link-row"><button type="button" class="primary" data-go-to-order="' + product.id
        + '">Перейти к заказу &rarr;</button></p>';
    if (canHaveBom) {
        html += '<p><a href="#bom/' + product.id + '">Открыть спецификацию (состав) &rarr;</a>'
            + '<br><a href="#route/' + product.id + '">Открыть маршрут (техпроцесс) &rarr;</a></p>';
    } else {
        html += '<p class="hint">Это ' + productTypeName(product.product_type).toLowerCase()
            + ' &mdash; у него нет своего состава, оно само входит в состав других изделий.</p>';
    }

    html += '<h3>Параметры</h3>';
    if ((extra.parameters || []).length) {
        var parameterGroups = groupParametersByName(extra.parameters, function (p) {
            return p.parameter_definition.param_group;
        });
        html += '<div class="table-wrap"><table class="refs-table product-params-table"><thead><tr>'
            + '<th>Параметр</th><th>Значение</th><th>Ед. изм.</th><th class="action-cell">Действия</th>'
            + '</tr></thead><tbody>';
        parameterGroups.forEach(function (group) {
            html += '<tr class="param-group-row"><td colspan="4">' + escapeHtml(group.name) + '</td></tr>';
            group.items.forEach(function (p) {
                html += '<tr class="parameter-edit" data-product-id="' + product.id + '" data-ppv-id="' + p.id
                    + '" data-type="' + p.parameter_definition.value_type + '">'
                    + '<td>' + escapeHtml(p.parameter_definition.name) + '</td>'
                    + '<td class="num">' + parameterInputHtml(p.parameter_definition, parameterCurrentValue(p)) + '</td>'
                    + '<td class="num">' + escapeHtml(p.parameter_definition.unit ? p.parameter_definition.unit.symbol || '' : '') + '</td>'
                    + '<td class="action-cell">'
                    + staffOnly('<button type="button" class="save-parameter-btn primary">Сохранить</button>'
                        + '<button type="button" class="small danger delete-parameter-btn" data-ppv-id="' + p.id + '" title="Удалить параметр" aria-label="Удалить параметр">&#10005;</button>')
                    + '</td></tr>';
            });
        });
        html += '</tbody></table></div>';
    } else {
        html += '<p class="muted">Значения параметров не заданы</p>';
    }

    // Добавление параметра — такая же строка под таблицей, как у характеристик
    if (missingParameters.length) {
        var firstMissing = groupParametersByName(missingParameters, function (p) { return p.param_group; })[0].items[0];
        html += '<form id="productParameterCreateForm" data-product-id="' + product.id + '" class="form-row">'
            + '<select name="parameter_definition_id" required>'
            + parameterGroupedOptions(missingParameters)
            + '</select>'
            + '<span class="parameter-create-field">'
            + parameterInputHtml(firstMissing, null)
            + '</span>'
            + '<button type="submit">Добавить параметр</button>'
            + '</form>';
    } else if ((availableParameters || []).length) {
        html += '<p class="muted">Все параметры класса уже заданы</p>';
    } else {
        html += '<p class="hint">Для класса изделия не задано ни одного параметра &mdash; добавить параметр нельзя. '
            + 'Параметры класса задаются во вкладке «Справочники».</p>';
    }
    html += '<p class="refs-link-row"><button type="button" class="link-button" data-open-refs="refs-sec-params">'
        + 'Параметры класса &mdash; в «Справочники» &rarr;</button></p>';

    // Характеристика — это значение перечисления из справочника, закреплённое за изделием.
    html += '<h3>Характеристики</h3>';
    if (extra.attributes && extra.attributes.length) {
        html += '<div class="table-wrap"><table class="refs-table product-params-table product-attributes-table"><thead><tr>'
            + '<th>Характеристика</th><th>Значение</th><th>Состав</th><th class="action-cell">Действия</th>'
            + '</tr></thead><tbody>';
        extra.attributes.forEach(function (a) {
            var composition = a.enum_value.value_real;
            html += '<tr class="attribute-edit" data-product-id="' + product.id + '" data-attribute-id="' + a.id + '">'
                + '<td>' + escapeHtml(a.enum_definition.description || '—') + '</td>'
                + '<td>' + formatEnumValue(a.enum_value) + '</td>'
                + '<td class="num">' + (composition === null || composition === undefined
                    ? '—' : formatNumber(composition) + ' ' + escapeHtml(a.enum_definition.unit_symbol || '')) + '</td>'
                + '<td class="action-cell">'
                + staffOnly('<button type="button" class="small danger delete-attribute-btn" data-attribute-id="' + a.id + '" title="Удалить характеристику" aria-label="Удалить характеристику">&#10005;</button>')
                + '</td></tr>';
        });
        html += '</tbody></table></div>';
    } else {
        html += '<p class="muted">Характеристики не заданы</p>';
    }

    if (!(availableEnums || []).length) {
        html += '<p class="hint">Для класса изделия не задано ни одного перечисления &mdash; добавить характеристику нельзя. '
            + 'Перечисления и их значения задаются во вкладке «Справочники».</p>';
    } else {
        html += '<form id="productCharacteristicForm" data-product-id="' + product.id + '" class="form-row">'
            + '<select name="enum_definition_id" required>'
            + availableEnums.map(function (e) {
                return '<option value="' + e.id + '" data-values="' + escapeHtml(JSON.stringify(e.values || [])) + '">'
                    + escapeHtml(e.description) + '</option>';
            }).join('')
            + '</select>'
            + '<select name="enum_value_id" required>'
            + (availableEnums[0].values || []).map(function (v) {
                return '<option value="' + v.id + '">' + formatEnumValue(v) + '</option>';
            }).join('')
            + '</select>'
            + '<input name="new_value" placeholder="Своё значение" title="Необязательно: если заполнить, значение добавится в перечисление">'
            + '<button type="submit">Добавить характеристику</button>'
            + '</form>';
    }
    html += '<p class="refs-link-row"><button type="button" class="link-button" data-open-refs="refs-sec-enums">'
        + 'Перечисления и значения &mdash; в «Справочники» &rarr;</button></p>';

    var categoryName = '';
    if (selectedCategoryId && getNodeById(selectedCategoryId)) {
        categoryName = getNodeById(selectedCategoryId).name;
    }
    var backText = categoryName ? ('К списку: ' + escapeHtml(categoryName)) : 'К списку товаров';
    productCard.innerHTML = '<p class="back-row"><button type="button" class="link-button" id="backToProductsBtn">'
        + '<span class="back-arrow" aria-hidden="true"><svg viewBox="0 0 24 24" fill="none" stroke="currentColor"'
        + ' stroke-width="2.4" stroke-linecap="round" stroke-linejoin="round"><path d="M19 12H5"/>'
        + '<path d="M11 6l-6 6 6 6"/></svg></span>' + backText + '</button></p>' + html;
    currentProductId = product.id;
    productClassNodeId = product.classifier_node_id;
    productCard.hidden = false;
    contentContainer.hidden = true;
    if (productSearchPanel) productSearchPanel.hidden = true;
    document.title = 'Карточка изделия — ' + BASE_TITLE;
    productCard.scrollIntoView({ block: 'start' });
}
// ---------- Окна добавления / перемещения ----------

function openModal(which) {
    which.hidden = false;
    overlay.hidden = false;
}

function closeModals() {
    modal.hidden = true;
    moveModal.hidden = true;
    overlay.hidden = true;
}

function fillNodeSelects() {
    var options = '';
    nodesData.forEach(function (n) {
        options += '<option value="' + n.id + '">' + escapeHtml(n.name) + '</option>';
    });

    parentSelect.innerHTML = '<option value="">— Корень —</option>' + options;
    newParentSelect.innerHTML = '<option value="">— Корень —</option>' + options;
    moveNodeSelect.innerHTML = '<option value="">— Выберите —</option>' + options;

    if (selectedCategoryId) parentSelect.value = selectedCategoryId;
    if (typeof updateKitSpecVisibility === 'function') updateKitSpecVisibility();
}

function getAddMode() {
    if (document.getElementById('type_kit').checked) return 'kit';
    if (document.getElementById('type_product').checked) return 'product';
    return 'category';
}

function isProductAddMode() {
    return getAddMode() !== 'category';
}

function loadProductsForKit() {
    if (productsForKit) return Promise.resolve(productsForKit);
    return apiRequest('/api/products/').then(function (list) {
        productsForKit = list || [];
        return productsForKit;
    });
}

function fillKitComponentSelect(select) {
    var selected = select.value;
    var html = '<option value="">— Выберите изделие —</option>';
    (productsForKit || []).forEach(function (p) {
        html += '<option value="' + p.id + '" data-unit-id="' + (p.unit_id || '')
            + '" data-name="' + escapeHtml(p.name) + '">'
            + escapeHtml(p.name) + ' (' + productTypeName(p.product_type).toLowerCase() + ')</option>';
    });
    select.innerHTML = html;
    if (selected) select.value = selected;
}

function fillKitComponentSelects() {
    document.querySelectorAll('#kitSpecRows .kit-component').forEach(fillKitComponentSelect);
}

function addKitSpecRow() {
    var rows = document.getElementById('kitSpecRows');
    if (!rows) return null;
    var row = document.createElement('div');
    row.className = 'kit-spec-row';
    row.innerHTML = '<select class="kit-component" required aria-label="Изделие в составе набора"></select>'
        + '<input type="number" class="kit-qty" min="0.001" step="any" value="1" required aria-label="Количество">'
        + '<button type="button" class="small danger kit-row-remove" title="Удалить позицию" aria-label="Удалить позицию">&#10005;</button>';
    rows.appendChild(row);
    var select = row.querySelector('.kit-component');
    if (productsForKit) {
        fillKitComponentSelect(select);
    } else {
        loadProductsForKit().then(function () {
            fillKitComponentSelects();
        }).catch(function (err) {
            showMessage(err.message, 'error');
        });
    }
    return row;
}

function resetKitSpecRows() {
    var rows = document.getElementById('kitSpecRows');
    if (rows) rows.innerHTML = '';
}

function setParentCategoryDisabled(disabled) {
    parentSelect.disabled = !!disabled;
    parentSelect.setAttribute('aria-disabled', disabled ? 'true' : 'false');
    var field = parentSelect.closest('.field');
    if (field) field.classList.toggle('field-locked', !!disabled);
}

function updateKitSpecVisibility() {
    var isProduct = isProductAddMode();
    var typeSel = document.getElementById('product_type');
    var isKit = isProduct && typeSel.value === 'kit';
    var specField = document.getElementById('kit_spec_field');
    if (specField) specField.hidden = !isKit;

    // У набора родительская категория всегда «Наборы» и не меняется
    if (isKit) {
        setDefaultKitParent();
        setParentCategoryDisabled(true);
    } else {
        setParentCategoryDisabled(false);
    }

    if (isKit) {
        var rows = document.getElementById('kitSpecRows');
        if (rows && !rows.querySelector('.kit-spec-row')) addKitSpecRow();
        loadProductsForKit().then(fillKitComponentSelects).catch(function (err) {
            showMessage(err.message, 'error');
        });
    }
}

function toggleProductFields() {
    var mode = getAddMode();
    var isProduct = mode !== 'category';
    var typeSel = document.getElementById('product_type');
    var typeField = document.getElementById('product_type_field');

    document.getElementById('product_fields').hidden = !isProduct;
    document.getElementById('unit_field').hidden = isProduct;

    // Если выбран товар или набор — применяем настройки категории
    if (isProduct && parentSelect.value) {
        applyProductDefaults(Number(parentSelect.value));
    }
    if (mode === 'kit') {
        typeSel.value = 'kit';
    }
    if (typeField) typeField.hidden = (mode === 'kit');

    var titles = { category: 'Добавить категорию', product: 'Добавить товар', kit: 'Добавить набор' };
    var titleEl = document.getElementById('addModalTitle');
    if (titleEl) titleEl.textContent = titles[mode] || 'Добавить вершину';

    updateKitSpecVisibility();
}

function toggleMoveType() {
    var reorder = document.getElementById('move_type_sibling').checked;
    document.getElementById('target_parent_div').hidden = reorder;
    document.getElementById('target_position_div').hidden = !reorder;
}

// Нельзя переместить вершину в себя или в потомка — такие пункты отключаем
function updateMoveOptions() {
    var selectedId = parseInt(moveNodeSelect.value, 10);
    var blocked = selectedId ? getDescendantsIds(selectedId).concat([selectedId]) : [];

    for (var i = 0; i < newParentSelect.options.length; i++) {
        var opt = newParentSelect.options[i];
        var isBlocked = blocked.indexOf(parseInt(opt.value, 10)) !== -1;
        opt.disabled = isBlocked;
        opt.classList.toggle('error-option', isBlocked);
    }

    var node = getNodeById(selectedId);
    if (!node) {
        targetPositionSelect.innerHTML = '<option value="">— Сначала выберите вершину —</option>';
        return;
    }
    var html = '<option value="">— В начало —</option>';
    nodesData.forEach(function (n) {
        if (n.id !== selectedId && n.parent_id === node.parent_id) {
            html += '<option value="' + n.id + '">' + escapeHtml(n.name) + '</option>';
        }
    });
    targetPositionSelect.innerHTML = html;
}

function afterChange(message, type) {
    showMessage(message, type || 'success');
    closeModals();
    return loadTree().then(function () {
        if (selectedCategoryId && getNodeById(selectedCategoryId)) {
            loadCategory(selectedCategoryId).then(function () { showMessage(message, type || 'success'); });
        }
    });
}

// Последовательно добавляет позиции спецификации только что созданного набора
function addKitSpecItems(kitId, specRows) {
    var result = { added: 0, errors: [] };
    var chain = Promise.resolve();
    specRows.forEach(function (row) {
        chain = chain.then(function () {
            return apiRequest('/api/bom/items/create/', 'POST', {
                parent_product_id: kitId,
                component_id: row.componentId,
                quantity: row.quantity,
                per_quantity: 1,
                unit_id: row.unitId
            })
                .then(function () { result.added += 1; })
                .catch(function (err) { result.errors.push(row.name + ': ' + err.message); });
        });
    });
    return chain.then(function () { return result; });
}

addForm.addEventListener('submit', function (e) {
    e.preventDefault();
    var mode = getAddMode();
    var isProduct = mode !== 'category';
    var typeSel = document.getElementById('product_type');
    var isKit = isProduct && typeSel.value === 'kit';
    var specRows = [];

    if (isKit) {
        var rowEls = Array.prototype.slice.call(document.querySelectorAll('#kitSpecRows .kit-spec-row'));
        if (!rowEls.length) {
            showMessage('Добавьте хотя бы одну позицию в спецификацию набора', 'error');
            return;
        }
        var seenComponents = {};
        for (var i = 0; i < rowEls.length; i++) {
            var sel = rowEls[i].querySelector('.kit-component');
            var qty = rowEls[i].querySelector('.kit-qty');
            if (!sel.value) {
                markFieldError(sel, 'Выберите изделие');
                sel.focus();
                return;
            }
            var q = Number(qty.value);
            if (!q || q <= 0) {
                markFieldError(qty, 'Количество должно быть больше нуля');
                qty.focus();
                return;
            }
            if (seenComponents[sel.value]) {
                markFieldError(sel, 'Это изделие уже добавлено в спецификацию');
                sel.focus();
                return;
            }
            seenComponents[sel.value] = true;
            var opt = sel.options[sel.selectedIndex];
            var unitId = opt.getAttribute('data-unit-id') || findUnitIdBySymbol('шт');
            if (!unitId) {
                showMessage('У выбранного изделия не задана единица измерения', 'error');
                return;
            }
            specRows.push({
                componentId: parseInt(sel.value, 10),
                quantity: qty.value,
                unitId: parseInt(unitId, 10),
                name: opt.getAttribute('data-name') || opt.textContent
            });
        }
    }

    var payload = {
        name: document.getElementById('name').value,
        parent_id: parentSelect.value || null
    };
    var url = '/api/categories/add/';

    if (isProduct) {
        url = '/api/products/add/';
        payload.sku = document.getElementById('sku').value || null;
        payload.designation = document.getElementById('designation').value || null;
        payload.product_type = mode === 'kit' ? 'kit' : typeSel.value;
        payload.unit_id = document.getElementById('product_unit_id').value
            ? Number(document.getElementById('product_unit_id').value)
            : null;
        payload.price = document.getElementById('price').value || 0;
        payload.supplier = document.getElementById('supplier').value;
        payload.weight_gram = document.getElementById('weight_gram').value || 0;
    } else {
        payload.unit = document.getElementById('unit').value || null;
        payload.base_unit_id = baseUnitSelect.value || null;
    }

    apiRequest(url, 'POST', payload)
        .then(function (created) {
            var finish = function (message, type) {
                addForm.reset();
                resetKitSpecRows();
                toggleProductFields();
                if (isProduct && payload.parent_id) {
                    selectedCategoryId = parseInt(payload.parent_id, 10);
                }
                return afterChange(message, type);
            };
            if (isKit && created && created.id) {
                return addKitSpecItems(created.id, specRows).then(function (specResult) {
                    var msg = 'Набор создан';
                    if (specResult.added) msg += ', позиций в спецификации: ' + specResult.added;
                    var reloaded = finish(msg);
                    if (specResult.errors.length) {
                        showMessage('Набор создан, но не все позиции добавились: ' + specResult.errors.join('; '), 'error');
                    }
                    return reloaded;
                });
            }
            return finish(mode === 'kit' ? 'Набор создан' : 'Добавлено');
        })
        .catch(function (err) {
            showMessage(err.message, 'error');
        });
});

moveForm.addEventListener('submit', function (e) {
    e.preventDefault();
    var categoryId = parseInt(moveNodeSelect.value, 10);
    var url, payload;

    if (document.getElementById('move_type_sibling').checked) {
        url = '/api/categories/reorder/';
        payload = {
            category_id: categoryId,
            target_position_id: targetPositionSelect.value ? parseInt(targetPositionSelect.value, 10) : null
        };
    } else {
        url = '/api/categories/move/';
        payload = {
            category_id: categoryId,
            new_parent_id: newParentSelect.value ? parseInt(newParentSelect.value, 10) : null
        };
    }

    apiRequest(url, 'PUT', payload)
        .then(function () { return afterChange('Перемещено'); })
        .catch(function (err) { showMessage(err.message, 'error'); });
});

function deleteItem(type, id, name) {
    if (!confirm('Удалить «' + name + '»?')) return;
    var url = type === 'category' ? '/api/categories/delete/' : '/api/products/delete/';

    apiRequest(url, 'DELETE', { delete_id: id })
        .then(function () {
            if (type === 'category' && id === selectedCategoryId) {
                selectedCategoryId = null;
                contentContainer.innerHTML = '<p class="muted">Выберите категорию в дереве слева.</p>';
                productCard.innerHTML = '';
            }
            return afterChange('Удалено', 'delete');
        })
        .catch(function (err) { showMessage(err.message, 'error'); });
}

// ---------- Обработчики ----------

document.getElementById('tab-catalog').addEventListener('click', function (e) {
    var t = e.target;

    if (t.closest('.tree-toggle')) {
        e.preventDefault();
        var toggle = t.closest('.tree-toggle');
        var nodeId = parseInt(toggle.getAttribute('data-id'), 10);
        expandedNodeIds[nodeId] = !expandedNodeIds[nodeId];
        renderTree();
    } else if (t.closest('.search-btn')) {
        e.preventDefault();
        runSearch(t.closest('.search-btn').getAttribute('data-type'));
    } else if (t.closest('#backToProductsBtn')) {
        e.preventDefault();
        if (location.hash.indexOf('#product/') === 0) {
            location.hash = 'catalog';
        } else {
            closeProductCard();
        }
    } else if (t.closest('.node-link')) {
        e.preventDefault();
        loadCategory(parseInt(t.closest('.node-link').getAttribute('data-id'), 10));
    } else if (t.closest('.delete-category-btn')) {
        var id = parseInt(t.closest('.delete-category-btn').getAttribute('data-id'), 10);
        deleteItem('category', id, getNodeById(id).name);
    } else if (t.closest('.delete-product-btn')) {
        var btn = t.closest('.delete-product-btn');
        deleteItem('product', parseInt(btn.getAttribute('data-id'), 10), btn.getAttribute('data-name'));
    } else if (t.closest('.product-row')) {
        openProductFromList(parseInt(t.closest('.product-row').getAttribute('data-id'), 10));
    } else if (t.closest('[data-go-to-order]')) {
        e.preventDefault();
        var orderBtn = t.closest('[data-go-to-order]');
        if (typeof openOrderForProduct === 'function') {
            openOrderForProduct(parseInt(orderBtn.getAttribute('data-go-to-order'), 10));
        }
    } else if (t.closest('.open-product')) {
        e.preventDefault();
        openProductFromList(parseInt(t.closest('.open-product').getAttribute('data-id'), 10));
    } else if (t.closest('.product-search-result')) {
        e.preventDefault();
        openProductFromList(parseInt(t.closest('.product-search-result').getAttribute('data-id'), 10));
    }
});

document.getElementById('openProductSearchBtn').onclick = function () {
    productSearchPanel.hidden = false;
    loadProductSearchCategories();
};
document.getElementById('closeProductSearchPanel').onclick = function () { productSearchPanel.hidden = true; };

// Импорт классификатора из внешней системы: JSON-файл {nodes: [...], products: [...]}
var importClassifierBtn = document.getElementById('importClassifierBtn');
var importClassifierFile = document.getElementById('importClassifierFile');
if (importClassifierBtn && importClassifierFile) {
    importClassifierBtn.onclick = function () {
        importClassifierFile.value = '';
        importClassifierFile.click();
    };
    importClassifierFile.onchange = function () {
        var file = importClassifierFile.files && importClassifierFile.files[0];
        if (!file) return;
        file.text().then(function (text) {
            var payload;
            try {
                payload = JSON.parse(text);
            } catch (e) {
                showMessage('Файл не является корректным JSON', 'error');
                return;
            }
            apiRequest('/api/categories/import/', 'POST', payload).then(function (data) {
                showMessage('Импортировано классов: ' + data.nodes.length + ', изделий: ' + data.products.length);
                return loadTree();
            }).catch(function (err) { showMessage(err.message, 'error'); });
        });
    };
}
productSearchCategory.onchange = loadProductSearchParameters;
document.getElementById('productSearchForm').addEventListener('submit', function (e) {
    e.preventDefault();
    var filters = [];
    var invalidRange = false;
    document.querySelectorAll('.parameter-filter').forEach(function (row) {
        var type = row.getAttribute('data-type');
        var parameterId = parseInt(row.getAttribute('data-id'), 10);
        if (type === 'enum') {
            var enumValue = row.querySelector('.filter-value').value;
            if (enumValue) filters.push({ parameter_definition_id: parameterId, value_enum_id: parseInt(enumValue, 10) });
            return;
        }
        if (type === 'str') {
            var textValue = row.querySelector('.filter-value').value.trim();
            if (textValue) filters.push({ parameter_definition_id: parameterId, value_str: textValue, operator: 'contains' });
            return;
        }
        var field = type === 'int' ? 'value_int' : 'value_real';
        var minEl = row.querySelector('.filter-min');
        var maxEl = row.querySelector('.filter-max');
        var min = minEl.value;
        var max = maxEl.value;
        var allowedMin = Number(minEl.getAttribute('min'));
        if (min !== '' && Number(min) < allowedMin) {
            invalidRange = true;
            markFieldError(minEl, 'Значение не может быть меньше ' + allowedMin);
            return;
        }
        if (max !== '' && Number(max) < allowedMin) {
            invalidRange = true;
            markFieldError(maxEl, 'Значение не может быть меньше ' + allowedMin);
            return;
        }
        if (min !== '' && max !== '' && Number(min) > Number(max)) {
            invalidRange = true;
            markFieldError(maxEl, 'Максимум не может быть меньше минимума');
            return;
        }
        if (min !== '') {
            var minFilter = { parameter_definition_id: parameterId, operator: 'gte' };
            minFilter[field] = type === 'int' ? parseInt(min, 10) : parseFloat(min);
            filters.push(minFilter);
        }
        if (max !== '') {
            var maxFilter = { parameter_definition_id: parameterId, operator: 'lte' };
            maxFilter[field] = type === 'int' ? parseInt(max, 10) : parseFloat(max);
            filters.push(maxFilter);
        }
    });
    if (invalidRange) {
        var badField = document.querySelector('#productSearchFilters .field-invalid');
        if (badField) badField.focus();
        return;
    }
    var categoryId = productSearchCategory.value;
    var url = categoryId ? '/api/products/for-category/' + categoryId + '/filter/' : '/api/products/filter/';
    apiRequest(url, 'POST', { filters: filters }).then(renderProductSearchResults)
        .catch(function (err) { showMessage(err.message, 'error'); });
});

document.addEventListener('submit', function (e) {
    if (e.target.id !== 'productEditForm') return;
    e.preventDefault();
    var payload = { product_id: e.target.getAttribute('data-id') };
    new FormData(e.target).forEach(function (value, key) { payload[key] = value; });
    apiRequest('/api/products/update/', 'PUT', payload).then(function () {
        showMessage('Изделие сохранено', 'success');
        loadProductCard(parseInt(payload.product_id, 10));
    }).catch(function (err) { showMessage(err.message, 'error'); });
});

document.addEventListener('change', function (e) {
    if (e.target.name === 'parameter_definition_id' && e.target.closest('#productParameterCreateForm')) {
        var parameterForm = e.target.closest('#productParameterCreateForm');
        var parameterOption = e.target.options[e.target.selectedIndex];
        var minData = parameterOption.getAttribute('data-min');
        var maxData = parameterOption.getAttribute('data-max');
        parameterForm.querySelector('.parameter-create-field').innerHTML = parameterInputHtml({
            value_type: parameterOption.getAttribute('data-type'),
            enum_values: JSON.parse(parameterOption.getAttribute('data-enum-values') || '[]'),
            min_value: minData === null ? null : Number(minData),
            max_value: maxData === null ? null : Number(maxData)
        }, null);
        return;
    }
    if (e.target.name !== 'enum_definition_id' || !e.target.closest('#productCharacteristicForm')) return;
    var characteristicForm = e.target.closest('#productCharacteristicForm');
    var values = JSON.parse(e.target.options[e.target.selectedIndex].getAttribute('data-values') || '[]');
    characteristicForm.querySelector('[name="enum_value_id"]').innerHTML = values.map(function (v) {
        return '<option value="' + v.id + '">' + formatEnumValue(v) + '</option>';
    }).join('');
});

document.addEventListener('click', function (e) {
    var saveButton = e.target.closest('.save-parameter-btn');
    if (saveButton) {
        createOrUpdateParameterValue(saveButton.closest('.parameter-edit'), 'PUT', false);
        return;
    }

    var deleteParameterButton = e.target.closest('.delete-parameter-btn');
    if (deleteParameterButton) {
        var parameterRow = deleteParameterButton.closest('.parameter-edit');
        if (!confirm('Удалить параметр?')) return;
        apiRequest('/api/product-parameters/' + parseInt(deleteParameterButton.getAttribute('data-ppv-id'), 10) + '/delete/', 'DELETE')
            .then(function () {
                showMessage('Параметр удалён', 'delete');
                loadProductCard(parseInt(parameterRow.getAttribute('data-product-id'), 10));
            })
            .catch(function (err) { showMessage(err.message, 'error'); });
        return;
    }

    var deleteAttributeButton = e.target.closest('.delete-attribute-btn');
    if (!deleteAttributeButton) return;
    var attributeRow = deleteAttributeButton.closest('.attribute-edit');
    if (!confirm('Удалить характеристику?')) return;
    apiRequest('/api/product-attributes/delete', 'DELETE', {
        product_attribute_value_id: parseInt(deleteAttributeButton.getAttribute('data-attribute-id'), 10)
    })
        .then(function () {
            showMessage('Характеристика удалена', 'delete');
            loadProductCard(parseInt(attributeRow.getAttribute('data-product-id'), 10));
        })
        .catch(function (err) { showMessage(err.message, 'error'); });
});
document.addEventListener('submit', function (e) {
    if (e.target.id === 'productParameterCreateForm') {
        e.preventDefault();
        createOrUpdateParameterValue(e.target, 'POST');
        return;
    }
    if (e.target.id === 'productCharacteristicForm') {
        e.preventDefault();
        createCharacteristic(e.target);
        return;
    }
});

// Строка таблицы параметров и форма добавления устроены одинаково,
// это позволяет сохранять и новые, и уже заданные значения одной функцией.
function createOrUpdateParameterValue(source, method) {
    var isNew = method === 'POST';
    var field = source.querySelector('[name="value"]');
    var value = field ? field.value : '';
    if (isNew && value === '') {
        if (field) {
            markFieldError(field, 'Введите значение параметра');
            field.focus();
        } else {
            showMessage('Введите значение параметра', 'error');
        }
        return;
    }

    var productId = parseInt(source.getAttribute('data-product-id'), 10);
    var payload = { product_id: productId };
    var type = source.getAttribute('data-type');

    if (isNew) {
        var select = source.querySelector('select[name="parameter_definition_id"]');
        payload.parameter_definition_id = parseInt(select.value, 10);
        type = select.options[select.selectedIndex].getAttribute('data-type');
    } else {
        payload.product_parameter_value_id = parseInt(source.getAttribute('data-ppv-id'), 10);
    }

    if (type === 'int') {
        payload.value_int = parseInt(value, 10);
    } else if (type === 'real') {
        payload.value_real = parseFloat(value);
    } else if (type === 'enum') {
        payload.value_enum_id = parseInt(value, 10);
    } else {
        payload.value_str = value;
    }

    var url = isNew ? '/api/product-parameters/create/' : '/api/product-parameters/update/';
    apiRequest(url, method, payload)
        .then(function () {
            showMessage(isNew ? 'Параметр добавлен' : 'Параметр сохранён', 'success');
            loadProductCard(productId);
        })
        .catch(function (err) { showMessage(err.message, 'error'); });
}

// Характеристика — значение перечисления из справочника либо новое значение для него
function createCharacteristic(form) {
    var productId = parseInt(form.getAttribute('data-product-id'), 10);
    var newValue = form.querySelector('[name="new_value"]').value.trim();
    var valuePromise = newValue
        ? apiRequest('/api/enum-values/add/', 'POST', {
            enum_definition_id: parseInt(form.querySelector('[name="enum_definition_id"]').value, 10),
            value_str: newValue
        })
        : Promise.resolve({ id: parseInt(form.querySelector('[name="enum_value_id"]').value, 10) });

    valuePromise.then(function (enumValue) {
        return apiRequest('/api/product-attributes/assign/', 'POST', {
            product_id: productId,
            enum_value_id: enumValue.id
        });
    })
        .then(function () {
            showMessage('Характеристика добавлена', 'success');
            loadProductCard(productId);
        })
        .catch(function (err) { showMessage(err.message, 'error'); });
}
function setDefaultKitParent() {
    var kitNode = nodesData.find(function (n) { return n.name === 'Наборы'; });
    if (kitNode) {
        parentSelect.value = String(kitNode.id);
    } else {
        var kitOpt = Array.prototype.find.call(parentSelect.options, function (o) {
            return o.textContent.trim() === 'Наборы';
        });
        if (kitOpt) parentSelect.value = kitOpt.value;
        else if (selectedCategoryId) parentSelect.value = selectedCategoryId;
    }
}

function resetAddModalForMode(mode) {
    addForm.reset();
    resetKitSpecRows();
    document.getElementById('type_category').checked = mode === 'category';
    document.getElementById('type_product').checked = mode === 'product';
    document.getElementById('type_kit').checked = mode === 'kit';
    var typeSel = document.getElementById('product_type');
    typeSel.value = mode === 'kit' ? 'kit' : 'part';

    if (mode === 'kit') {
        setDefaultKitParent();
    } else if (selectedCategoryId) {
        parentSelect.value = selectedCategoryId;
    }

    toggleProductFields();
    if (isProductAddMode() && parentSelect.value) {
        applyProductDefaults(Number(parentSelect.value));
        if (mode === 'kit') typeSel.value = 'kit';
        updateKitSpecVisibility();
    }
    openModal(modal);
}

document.getElementById('openModalBtn').onclick = function () { resetAddModalForMode('category'); };
document.getElementById('openMoveModalBtn').onclick = function () {
    openModal(moveModal);
    updateMoveOptions();
};

var cancelButtons = document.querySelectorAll('.cancel-btn');
for (var i = 0; i < cancelButtons.length; i++) cancelButtons[i].onclick = closeModals;
overlay.onclick = closeModals;
document.addEventListener('keydown', function (e) {
    if (e.key === 'Escape') closeModals();
});

document.getElementById('type_category').onchange = function () {
    if (this.checked && parentSelect.disabled) {
        parentSelect.disabled = false;
        parentSelect.value = selectedCategoryId ? String(selectedCategoryId) : '';
    }
    toggleProductFields();
};
document.getElementById('type_product').onchange = function () {
    if (this.checked && parentSelect.disabled) {
        parentSelect.disabled = false;
        parentSelect.value = selectedCategoryId ? String(selectedCategoryId) : '';
        document.getElementById('product_type').value = 'part';
    }
    toggleProductFields();
};
document.getElementById('type_kit').onchange = function () {
    if (this.checked) setDefaultKitParent();
    toggleProductFields();
};
document.getElementById('product_type').onchange = function () { updateKitSpecVisibility(); };
document.getElementById('kitAddSpecRow').onclick = function () { addKitSpecRow(); };
document.getElementById('kitSpecRows').addEventListener('click', function (e) {
    var rm = e.target.closest('.kit-row-remove');
    if (!rm) return;
    var row = rm.closest('.kit-spec-row');
    if (row) row.remove();
});
// При изменении родительской категории настраиваем товар
parentSelect.addEventListener('change', function () {

    if (!isProductAddMode()) {
        return;
    }

    var catId = Number(this.value);
    var mode = getAddMode();

    if (mode === 'kit') {
        document.getElementById('product_type').value = 'kit';
        updateKitSpecVisibility();
        return;
    }

    if (catId) {
        applyProductDefaults(catId);
        updateKitSpecVisibility();
    }
});
document.getElementById('move_type_parent').onchange = toggleMoveType;
document.getElementById('move_type_sibling').onchange = toggleMoveType;
moveNodeSelect.onchange = updateMoveOptions;

toggleProductFields();
toggleMoveType();
loadTree();
loadBaseUnits();
