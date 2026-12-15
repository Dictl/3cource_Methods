var configState = { products: [], parameters: [], template: [], rules: [], functions: [], variants: [], hasTemplate: false, orderId: null, variantId: null, values: {}, orderVariantsReady: true,
    slots: [], nodes: [], components: {}, slotCandidates: {}, defaultRules: [], checkReport: null, docsVariantId: null,
    orderEdit: null, currentOrder: null, pendingOrderProductId: null };

// Тип значения параметра компонента (справочник) -> тип узла выражения
var _SLOT_PARAM_TYPE_MAP = { int: 'number', real: 'number', str: 'text', enum: 'text' };

function configSlotByKey(key) {
    return configState.slots.find(function (slot) { return slot.key === key; });
}

// ---------- общие помощники заказов и конфигуратора ----------

function configIsPrivileged() {
    // После подтверждения заказа изменения доступны только суперпользователю
    return document.body.classList.contains('superuser');
}

function orderIsLocked(order) {
    return !!order && order.status === 'in_progress' && !configIsPrivileged();
}

function orderStatusLabel(status) {
    return status === 'in_progress' ? 'В процессе' : 'Новый';
}

function goToTab(name) {
    if (location.hash === '#' + name) {
        showTab(name);
    } else {
        location.hash = name;
    }
}

function updateOrderControlsLocked(order) {
    var locked = orderIsLocked(order);
    ['orderProductSelect', 'orderQuantity', 'orderVariantSelect'].forEach(function (id) {
        var el = document.getElementById(id);
        if (el) el.disabled = locked;
    });
    var addBtn = document.getElementById('orderAddLine');
    if (addBtn) addBtn.disabled = locked || !configState.orderVariantsReady;
}

function variantDescription(variant) {
    var params = Object.keys(variant.parameters || {}).map(function (key) {
        var parameter = (configState.template || []).find(function (item) { return item.key === key; });
        var value = variant.parameters[key];
        return (parameter ? parameter.label : key) + ': '
            + (value === null ? '—' : typeof value === 'object' ? JSON.stringify(value) : String(value));
    }).join('; ');
    return '№' + variant.id + (params ? ' — ' + params : '');
}

function applyConfigVariantSelection(variantId) {
    var variant = (configState.variants || []).find(function (v) { return Number(v.id) === Number(variantId); });
    if (!variant) return;
    configState.values = Object.assign({}, variant.parameters || {});
    renderConfigParameters(configState.values);
    var components = {};
    (variant.components || []).forEach(function (c) { if (c.slot_key) components[c.slot_key] = c.component_id; });
    configState.components = components;
    document.querySelectorAll('#configComponents [data-component-slot]').forEach(function (sel) {
        var key = sel.dataset.componentSlot;
        var value = components[key];
        if (value != null && Array.prototype.some.call(sel.options, function (o) { return o.value === String(value); })) {
            sel.value = String(value);
        } else {
            sel.value = '';
        }
    });
    collectConfigValues();
    runConfigCheck();
}

function clearOrderEditExistingSelection() {
    var ctx = configState.orderEdit;
    if (!ctx) return;
    var sel = document.getElementById('configExistingVariantSelect');
    if (sel && sel.value) {
        sel.value = '';
        ctx.selectedVariantId = null;
    }
}

function cancelOrderEditContext() {
    var ctx = configState.orderEdit;
    configState.orderEdit = null;
    renderOrderEditContext();
    if (ctx) {
        configState.orderId = ctx.orderId;
        goToTab('orders');
        window.scrollTo({ top: 0, behavior: 'smooth' });
    }
}

function renderOrderEditContext() {
    var box = document.getElementById('configOrderEditBox');
    if (!box) return;
    var ctx = configState.orderEdit;
    if (!ctx) { box.hidden = true; box.innerHTML = ''; return; }
    var product = (configState.products || []).find(function (p) { return Number(p.id) === Number(ctx.productId); });
    var variants = configState.variants || [];
    var selected = ctx.selectedVariantId ? String(ctx.selectedVariantId) : '';
    var options = '<option value="">— Создать новую конфигурацию —</option>' + variants.map(function (v) {
        return '<option value="' + v.id + '"' + (String(v.id) === selected ? ' selected' : '') + '>'
            + escapeHtml(variantDescription(v)) + '</option>';
    }).join('');
    var modeLabel = ctx.lineId ? 'Редактирование позиции заказа' : 'Новая позиция заказа';
    var productLabel = product
        ? (product.designation ? product.designation + ' — ' : '') + product.name
        : ('изделие id=' + ctx.productId);
    box.hidden = false;
    box.innerHTML = '<div class="order-edit-head"><strong>' + escapeHtml(modeLabel) + '</strong>'
        + '<button type="button" class="small" id="configOrderEditCancel">Отмена</button></div>'
        + '<p class="hint">Изделие: ' + escapeHtml(productLabel)
        + (ctx.quantity ? ', количество: ' + escapeHtml(String(ctx.quantity)) : '') + '</p>'
        + '<div class="form-row"><label for="configExistingVariantSelect">Вариант исполнения:</label>'
        + '<select id="configExistingVariantSelect">' + options + '</select></div>'
        + '<p class="hint">Выберите существующую конфигурацию или «Создать новую конфигурацию», заполните параметры и нажмите «Подтвердить конфигурацию».</p>';
    var select = document.getElementById('configExistingVariantSelect');
    if (!selected || !variants.some(function (v) { return String(v.id) === selected; })) {
        select.value = '';
    } else {
        select.value = selected;
    }
    select.addEventListener('change', function () {
        ctx.selectedVariantId = this.value ? Number(this.value) : null;
        if (this.value) applyConfigVariantSelection(Number(this.value));
    });
    document.getElementById('configOrderEditCancel').addEventListener('click', cancelOrderEditContext);
    if (select.value) applyConfigVariantSelection(Number(select.value));
}

function openConfiguratorForOrderLine(orderId, lineId, productId, variantId) {
    return apiRequest('/api/configuration/' + productId + '/').then(function (data) {
        if (!data.has_template) {
            showMessage('Для этого изделия не настроен шаблон конфигурации', 'error');
            return;
        }
        configState.orderEdit = {
            orderId: Number(orderId), lineId: lineId ? Number(lineId) : null,
            productId: Number(productId), quantity: null,
            selectedVariantId: variantId ? Number(variantId) : null
        };
        configState.orderId = Number(orderId);
        window.scrollTo({ top: 0, behavior: 'smooth' });
        goToTab('configurator');
    }).catch(function (error) { showMessage(error.message, 'error'); });
}

function openConfiguratorForNewOrderLine(orderId, productId, quantity) {
    configState.orderEdit = {
        orderId: Number(orderId), lineId: null,
        productId: Number(productId), quantity: Number(quantity),
        selectedVariantId: null
    };
    configState.orderId = Number(orderId);
    configState.orderVariantsReady = true;
    window.scrollTo({ top: 0, behavior: 'smooth' });
    goToTab('configurator');
}

function configClassOptions(selectedId) {
    // В свёрнутом виде выбранный класс показываем без отступа, а в раскрытом списке — с отступами по уровню дерева
    return '<option value="">— Класс —</option>' + configState.nodes.map(function (n) {
        var name = escapeHtml(String(n.name));
        return '<option value="' + n.id + '" data-level="' + n.level + '" data-name="' + name + '"' +
            (String(selectedId) === String(n.id) ? ' selected' : '') + '>' + name + '</option>';
    }).join('');
}

function setSlotClassOptionsIndent(select, indented) {
    if (!select || !select.options) return;
    Array.prototype.forEach.call(select.options, function (option) {
        if (option.dataset.level === undefined) return;
        var level = Number(option.dataset.level) || 0;
        var name = option.dataset.name !== undefined ? option.dataset.name : option.textContent;
        // Выбранный пункт не сдвигаем, чтобы в свёрнутом поле не появлялся отступ
        var prefix = indented && option.index !== select.selectedIndex
            ? new Array(level + 1).join('\u00a0\u00a0\u00a0') : '';
        var next = prefix + name;
        if (option.textContent !== next) option.textContent = next;
    });
}

tabLoaders.configurator = function () {
    Promise.all([apiRequest('/api/products/'), apiRequest('/api/tree/'), apiRequest('/api/parameters/')]).then(function (results) {
        configState.products = results[0];
        configState.nodes = results[1];
        configState.parameters = results[2] || [];
        fillConfigProductSelects();
        // Если конфигуратор открыт из позиции заказа — сразу выбираем её изделие
        if (configState.orderEdit && configState.orderEdit.productId) {
            var editProductId = Number(configState.orderEdit.productId);
            var configSelect = document.getElementById('configProductSelect');
            if (configState.products.some(function (p) { return Number(p.id) === editProductId; })) {
                configSelect.value = String(editProductId);
                renderOrderEditContext();
                loadConfigProduct(editProductId);
            }
        }
        loadConfigTemplates();
        loadDefaultRules();
    }).catch(function (error) { showMessage(error.message, 'error'); });
};

// Вкладка «Заказы»: заказы, список изделий для добавления в заказ, номер и срок заказа
tabLoaders.orders = function () {
    configState.orderEdit = null;
    renderOrderEditContext();
    Promise.all([apiRequest('/api/products/'), apiRequest('/api/orders/'), apiRequest('/api/orders/next-number/')]).then(function (results) {
        configState.products = results[0];
        fillConfigProductSelects();
        renderOrders(results[1]);
        if (configState.pendingOrderProductId) {
            var pendingProductId = String(configState.pendingOrderProductId);
            configState.pendingOrderProductId = null;
            var productSelectEl = document.getElementById('orderProductSelect');
            if (productSelectEl && Array.prototype.some.call(productSelectEl.options, function (option) { return option.value === pendingProductId; })) {
                productSelectEl.value = pendingProductId;
                productSelectEl.dispatchEvent(new Event('change'));
                productSelectEl.scrollIntoView({ behavior: 'smooth', block: 'center' });
            }
        }
        document.getElementById('orderNumber').value = results[2].number;
        prefillOrderContact(false);
        setOrderDueDateDefaults();
        if (configState.orderId) return loadOrderDetail();
        configState.currentOrder = null;
        document.getElementById('orderLines').innerHTML = '';
        updateOrderControlsLocked(null);
    }).catch(function (error) { showMessage(error.message, 'error'); });
};

function localTodayString() {
    var now = new Date();
    var offset = now.getTimezoneOffset();
    var local = new Date(now.getTime() - offset * 60 * 1000);
    return local.toISOString().slice(0, 10);
}

function renderConfigFunctions() {
    document.getElementById('configFunctions').innerHTML = renderTable([
        { title: 'Название', className: 'function-text', render: function (fn) { return escapeHtml(fn.name); } },
        { title: 'Аргументы', className: 'function-text', render: function (fn) {
            return fn.arguments.map(function (argument) { return escapeHtml(argument.label) + ': ' + escapeHtml(argument.type); }).join('; ') || 'Нет';
        } },
        { title: 'Результат', className: 'function-text', render: function (fn) { return escapeHtml(fn.return_type); } },
        { title: 'Выражение', className: 'function-text function-expression', render: function (fn) { return escapeHtml(complexExpressionDescription(fn.expression, fn.arguments)); } },
        { title: 'Действия', className: 'action-cell', render: function (fn) {
            return '<button type="button" data-edit-function="' + fn.id + '">Изменить</button> ' +
                '<button type="button" class="danger" data-delete-function="' + fn.id + '">Удалить</button>';
        } }
    ], configState.functions, 'Библиотека функций пока пуста', 'refs-table');
}

function loadConfigurationFunctions() {
    return apiRequest('/api/configuration/functions/').then(function (functions) {
        configState.functions = functions;
        renderConfigFunctions();
        return functions;
    }).catch(function (error) {
        showMessage(error.message, 'error');
    });
}

function setOrderDueDateDefaults() {
    var dueDate = document.getElementById('orderDueDate');
    dueDate.min = localTodayString();
    if (!dueDate.value || dueDate.value < dueDate.min) dueDate.value = dueDate.min;
}

function loadNextOrderNumber() {
    return apiRequest('/api/orders/next-number/').then(function (data) {
        document.getElementById('orderNumber').value = data.number;
    });
}

function loadOrderVariants(productId) {
    var wrap = document.getElementById('orderVariantWrap');
    var select = document.getElementById('orderVariantSelect');
    var addButton = document.getElementById('orderAddLine');
    var locked = orderIsLocked(configState.currentOrder);
    configState.orderVariantsReady = false;
    addButton.disabled = true;
    if (!productId) {
        wrap.hidden = true;
        select.innerHTML = '<option value="">— По параметрам конфигуратора —</option>';
        select.disabled = locked;
        configState.orderVariantsReady = true;
        addButton.disabled = locked;
        return Promise.resolve();
    }
    wrap.hidden = true;
    select.innerHTML = '<option value="">Загрузка вариантов...</option>';
    return Promise.all([
        apiRequest('/api/configuration/' + productId + '/'),
        apiRequest('/api/configuration/variants/?product_id=' + encodeURIComponent(productId))
    ]).then(function (results) {
        if (Number(document.getElementById('orderProductSelect').value) !== productId) return;
        if (!results[0].has_template) {
            wrap.hidden = true;
            select.innerHTML = '<option value="">— Без варианта —</option>';
        } else {
            wrap.hidden = false;
            var variants = results[1] || [];
            var variantsHtml = variants.map(function (variant) {
                var labels = Object.keys(variant.parameters || {}).map(function (key) {
                    var parameter = results[0].template.find(function (item) { return item.key === key; });
                    return (parameter ? parameter.label : key) + ': ' + String(variant.parameters[key]);
                }).join('; ');
                return '<option value="' + variant.id + '">№' + variant.id + (labels ? ' — ' + escapeHtml(labels) : '') + '</option>';
            }).join('');
            select.innerHTML = variantsHtml + '<option value="">— Создать новую конфигурацию —</option>';
        }
        configState.orderVariantsReady = true;
        select.disabled = orderIsLocked(configState.currentOrder);
        addButton.disabled = orderIsLocked(configState.currentOrder);
    });
}

function fillConfigProductSelects() {
    var configSelect = document.getElementById('configProductSelect');
    var orderSelect = document.getElementById('orderProductSelect');
    var previous = configSelect.value;
    configSelect.innerHTML = '<option value="">— Выберите изделие —</option>';
    orderSelect.innerHTML = '<option value="">— Выберите изделие —</option>';
    configState.products.forEach(function (product) {
        var option = '<option value="' + product.id + '">' + escapeHtml(product.name) + '</option>';
        orderSelect.insertAdjacentHTML('beforeend', option);
        // Конфигуратор — для изделий, у которых может быть состав.
        if (['part', 'assembly', 'kit', 'complex'].indexOf(product.product_type) !== -1) {
            configSelect.insertAdjacentHTML('beforeend', option);
        }
    });
    if (previous && configSelect.querySelector('option[value="' + previous + '"]')) {
        configSelect.value = previous;
    }
}

// Подсказка о допустимом диапазоне рядом с названием параметра
function configRangeHint(p) {
    if (p.type !== 'number' && p.type !== 'integer') return '';
    var hasMin = p.min !== undefined && p.min !== null;
    var hasMax = p.max !== undefined && p.max !== null;
    if (hasMin && hasMax) return ' (' + p.min + '–' + p.max + ')';
    if (hasMin) return ' (от ' + p.min + ')';
    if (hasMax) return ' (до ' + p.max + ')';
    return '';
}

function renderConfigParameters(values) {
    var box = document.getElementById('configParameters');
    if (!configState.template.length) {
        box.innerHTML = document.getElementById('configProductSelect').value
            ? '<p class="muted">Параметров нет. Нажмите «Добавить параметр», чтобы описать, что заполняет заказчик.</p>'
            : '<p class="muted">Сначала выберите изделие.</p>';
        return;
    }
    box.innerHTML = configState.template.map(function (p, i) {
        var raw = values && values[p.key] !== undefined && values[p.key] !== null ? values[p.key] : '';
        var id = 'cfgParam_' + i;
        var key = escapeHtml(String(p.key));
        var input;
        if (p.type === 'enum') {
            input = '<select id="' + id + '" data-param="' + key + '"><option value="">— Выберите —</option>' + (p.choices || []).map(function (choice) { return '<option value="' + escapeHtml(String(choice)) + '" ' + (String(raw) === String(choice) ? 'selected' : '') + '>' + escapeHtml(String(choice)) + '</option>'; }).join('') + '</select>';
        } else if (p.type === 'boolean') {
            input = '<select id="' + id + '" data-param="' + key + '"><option value="">— Выберите —</option><option value="true" ' + (raw === true ? 'selected' : '') + '>Да</option><option value="false" ' + (raw === false ? 'selected' : '') + '>Нет</option></select>';
        } else {
            var numeric = p.type === 'number' || p.type === 'integer';
            input = '<input id="' + id + '" data-param="' + key + '" type="' + (numeric ? 'number' : 'text') + '"' + (numeric ? ' step="' + (p.type === 'integer' ? '1' : 'any') + '"' : '') + (p.min !== undefined && p.min !== null ? ' min="' + escapeHtml(String(p.min)) + '"' : '') + (p.max !== undefined && p.max !== null ? ' max="' + escapeHtml(String(p.max)) + '"' : '') + ' value="' + escapeHtml(String(raw)) + '">';
        }
        return '<div class="form-row"><label for="' + id + '">' + escapeHtml(String(p.label) + configRangeHint(p)) + '</label>' + input + '<button type="button" data-edit-param="' + i + '">Изменить</button><button type="button" class="danger" data-remove-param="' + i + '">Удалить</button></div>';
    }).join('');
    box.querySelectorAll('[data-param]').forEach(function (input) { input.addEventListener('change', function () { configState.values[input.dataset.param] = parseConfigValue(input); clearOrderEditExistingSelection(); runConfigCheck(); }); });
}

function parseConfigValue(input) {
    var p = configState.template.find(function (item) { return item.key === input.dataset.param; });
    if (p.type === 'number') return input.value === '' ? null : Number(input.value);
    if (p.type === 'integer') return input.value === '' ? null : parseInt(input.value, 10);
    if (p.type === 'boolean') return input.value === '' ? null : input.value === 'true';
    return input.value;
}

function collectConfigValues() {
    var result = {};
    document.querySelectorAll('#configParameters [data-param]').forEach(function (input) { result[input.dataset.param] = parseConfigValue(input); });
    configState.values = result;
    return result;
}

function renderConfigRules() {
    var nameCounts = {};
    configState.rules.forEach(function (rule) {
        var key = rule.name.trim().toLocaleLowerCase('ru-RU');
        nameCounts[key] = (nameCounts[key] || 0) + 1;
    });
    document.getElementById('configRules').innerHTML = configState.rules.length ? '<ul>' + configState.rules.map(function (r) {
        var duplicate = nameCounts[r.name.trim().toLocaleLowerCase('ru-RU')] > 1;
        var displayName = escapeHtml(r.name) + (duplicate ? ' <span class="muted">(правило №' + escapeHtml(String(r.id)) + ')</span>' : '');
        var description = expressionToConfigRuleNode(r.expression)
            ? describeConfigExpression(r.expression)
            : complexExpressionDescription(r.expression);
        return '<li><strong>' + displayName + ':</strong> ' + escapeHtml(description) +
            (r.description ? ' <span class="muted">— ' + escapeHtml(r.description) + '</span>' : '') +
            (ruleRequirementsText(r.expression)
                ? '<div class="muted">Требует ' + escapeHtml(ruleRequirementsText(r.expression)) + '</div>'
                : '') +
            (r.arguments && r.arguments.length
                ? '<div class="muted">Аргументы: ' + escapeHtml(r.arguments.map(function (a) { return a.label; }).join(', ')) + '</div>'
                : '') +
            ' <button type="button" data-edit-rule="' + r.id + '"' +
            (isConfigRuleEditable(r.expression) ? '' : ' disabled title="Это правило нельзя изменить в ручном конструкторе"') + '>Изменить</button>' +
            ' <button type="button" class="danger" data-delete-rule="' + r.id + '">Удалить</button></li>';
    }).join('') + '</ul>' : '<p class="muted">Ограничения не заданы</p>';
}

function describeConfigExpression(expression) {
    if (!expression || typeof expression !== 'object') return 'Сложное условие';
    if (expression.param) {
        var parameter = configState.template.find(function (item) { return item.key === expression.param; });
        return parameter ? parameter.label : expression.param;
    }
    if (Object.prototype.hasOwnProperty.call(expression, 'const')) {
        return Array.isArray(expression.const) ? expression.const.join(', ') : String(expression.const);
    }
    var labels = {
        and: 'И', or: 'ИЛИ', eq: '=', ne: '≠', gt: '>', gte: '≥',
        lt: '<', lte: '≤', in: '∈'
    };
    var args = (expression.args || []).map(describeConfigExpression);
    if (expression.op === 'and' || expression.op === 'or') return '(' + args.join(' ' + labels[expression.op] + ' ') + ')';
    if (labels[expression.op] && args.length === 2) return args[0] + ' ' + labels[expression.op] + ' ' + args[1];
    return 'Сложное условие';
}

function newConfigRuleCondition() {
    return { type: 'condition', param: '', operator: 'gte', value: '' };
}

function newConfigRuleGroup() {
    return { type: 'group', op: 'and', children: [newConfigRuleCondition()] };
}

var configRuleTree = newConfigRuleGroup();
var configRuleEditingId = null;
var configRuleMode = 'simple';
var configComplexDraftInitialized = false;

function setConfigRuleMode(mode) {
    configRuleMode = mode;
    document.getElementById('configRuleConditions').hidden = mode !== 'simple';
    document.getElementById('configComplexEditor').hidden = mode !== 'complex';
    document.querySelectorAll('input[name="configRuleMode"]').forEach(function (radio) { radio.checked = radio.value === mode; });
}

function configRuleOperators(parameter) {
    if (!parameter) return [];
    if (parameter.type === 'number' || parameter.type === 'integer') {
        return [['eq', '='], ['ne', '≠'], ['gt', '>'], ['gte', '≥'], ['lt', '<'], ['lte', '≤'], ['in', '∈']];
    }
    return [['eq', '='], ['ne', '≠'], ['in', '∈']];
}

function getConfigRuleNode(path) {
    return path.split('.').filter(Boolean).reduce(function (node, index) {
        return node.children[Number(index)];
    }, configRuleTree);
}

function renderConfigRuleCondition(condition, path, parentPath, canRemove) {
    var parameter = configState.template.find(function (item) { return item.key === condition.param; });
    var parameters = '<option value="">— Параметр —</option>' + configState.template.map(function (item) {
        return '<option value="' + escapeHtml(item.key) + '"' + (condition.param === item.key ? ' selected' : '') + '>' + escapeHtml(item.label) + '</option>';
    }).join('');
    var operators = configRuleOperators(parameter);
    if (!operators.some(function (item) { return item[0] === condition.operator; })) condition.operator = operators.length ? operators[0][0] : '';
    var operatorOptions = operators.map(function (item) {
        return '<option value="' + item[0] + '"' + (condition.operator === item[0] ? ' selected' : '') + '>' + item[1] + '</option>';
    }).join('');
    var valueControl = '';
    if (parameter && condition.operator === 'in') {
        valueControl = '<textarea data-rule-value="' + path + '" rows="2" placeholder="Одно значение в строке">' + escapeHtml(condition.value) + '</textarea>';
    } else if (parameter && parameter.type === 'enum') {
        valueControl = '<select data-rule-value="' + path + '"><option value="">— Значение —</option>' + (parameter.choices || []).map(function (choice) {
            return '<option value="' + escapeHtml(String(choice)) + '"' + (condition.value === String(choice) ? ' selected' : '') + '>' + escapeHtml(String(choice)) + '</option>';
        }).join('') + '</select>';
    } else if (parameter && parameter.type === 'boolean') {
        valueControl = '<select data-rule-value="' + path + '"><option value="">— Значение —</option><option value="true"' + (condition.value === 'true' ? ' selected' : '') + '>Да</option><option value="false"' + (condition.value === 'false' ? ' selected' : '') + '>Нет</option></select>';
    } else if (parameter) {
        valueControl = '<input data-rule-value="' + path + '" type="' + (parameter.type === 'number' || parameter.type === 'integer' ? 'number' : 'text') + '"' +
            (parameter.type === 'integer' ? ' step="1"' : parameter.type === 'number' ? ' step="any"' : '') +
            ' value="' + escapeHtml(condition.value) + '" placeholder="Значение">';
    }
    return '<div class="config-rule-condition">' +
        '<select data-rule-param="' + path + '">' + parameters + '</select>' +
        '<select data-rule-operator="' + path + '"' + (!parameter ? ' disabled' : '') + '>' + operatorOptions + '</select>' +
        valueControl +
        '<button type="button" class="danger" data-remove-rule-node="' + path + '"' + (!canRemove ? ' disabled' : '') + '>Убрать</button></div>';
}

function renderConfigRuleGroup(group, path, isRoot, canRemove) {
    var children = group.children.map(function (child, index) {
        var childPath = path ? path + '.' + index : String(index);
        return child.type === 'group'
            ? renderConfigRuleGroup(child, childPath, false, group.children.length > 1)
            : renderConfigRuleCondition(child, childPath, path, group.children.length > 1);
    }).join('');
    return '<fieldset class="config-rule-group' + (isRoot ? ' config-rule-root' : '') + '">' +
        '<legend>' + (isRoot ? 'Условия правила' : 'Группа условий') + '</legend>' +
        '<label class="config-rule-join">Связать условия: <select data-rule-group-op="' + path + '">' +
        '<option value="and"' + (group.op === 'and' ? ' selected' : '') + '>И</option>' +
        '<option value="or"' + (group.op === 'or' ? ' selected' : '') + '>ИЛИ</option></select></label>' +
        '<div class="config-rule-children">' + children + '</div>' +
        '<div class="config-rule-group-actions">' +
        '<button type="button" data-add-rule-condition="' + path + '">Добавить условие</button>' +
        '<button type="button" data-add-rule-group="' + path + '">Добавить группу</button>' +
        (isRoot ? '' : '<button type="button" class="danger" data-remove-rule-node="' + path + '"' + (!canRemove ? ' disabled' : '') + '>Убрать группу</button>') +
        '</div></fieldset>';
}

function renderConfigRuleConditions() {
    document.getElementById('configRuleConditions').innerHTML = renderConfigRuleGroup(configRuleTree, '', true);
    renderConfigComplexEditors();
}

function buildConfigRuleExpression(group) {
    var args = [];
    for (var i = 0; i < group.children.length; i++) {
        var child = group.children[i];
        if (child.type === 'group') {
            var nested = buildConfigRuleExpression(child);
            if (nested.error) return nested;
            args.push(nested.expression);
            continue;
        }
        var parameter = configState.template.find(function (item) { return item.key === child.param; });
        if (!parameter) return { error: 'Выберите параметр для каждого условия' };
        var rawValue = child.value.trim();
        var values = child.operator === 'in' ? rawValue.split(/\r?\n/).map(function (value) { return value.trim(); }).filter(Boolean) : [rawValue];
        if (!values.length || values.some(function (value) { return value === ''; })) return { error: 'Заполните значение для каждого условия' };
        var typedValues = [];
        for (var j = 0; j < values.length; j++) {
            var value = values[j];
            if (parameter.type === 'number' || parameter.type === 'integer') {
                var number = Number(value);
                if (!isFinite(number) || parameter.type === 'integer' && !Number.isInteger(number)) {
                    return { error: 'Для параметра «' + parameter.label + '» введите ' + (parameter.type === 'integer' ? 'целое число' : 'число') };
                }
                typedValues.push(number);
            } else if (parameter.type === 'boolean') {
                typedValues.push(value === 'true');
            } else {
                typedValues.push(value);
            }
        }
        args.push({ op: child.operator, args: [{ param: parameter.key }, { const: child.operator === 'in' ? typedValues : typedValues[0] }] });
    }
    if (!args.length) return { error: 'Добавьте хотя бы одно условие в каждую группу' };
    return { expression: args.length === 1 ? args[0] : { op: group.op, args: args } };
}

function expressionToConfigRuleNode(expression) {
    if (!expression || typeof expression !== 'object') return null;
    if (expression.op === 'and' || expression.op === 'or') {
        if (!Array.isArray(expression.args) || !expression.args.length) return null;
        var children = expression.args.map(expressionToConfigRuleNode);
        if (children.some(function (child) { return !child; })) return null;
        return { type: 'group', op: expression.op, children: children };
    }
    if (!Array.isArray(expression.args) || expression.args.length !== 2 ||
        !expression.args[0] || !expression.args[0].param || !expression.args[1] ||
        !Object.prototype.hasOwnProperty.call(expression.args[1], 'const')) return null;
    var parameter = configState.template.find(function (item) { return item.key === expression.args[0].param; });
    if (!configRuleOperators(parameter).some(function (operator) { return operator[0] === expression.op; })) return null;
    var value = expression.args[1].const;
    if (expression.op === 'in' && !Array.isArray(value)) return null;
    return {
        type: 'condition',
        param: expression.args[0].param,
        operator: expression.op,
        value: Array.isArray(value) ? value.join('\n') : String(value)
    };
}

var configComplexTree = { type: 'op', op: 'gte', children: [{ type: 'param', key: '' }, { type: 'const', valueType: 'number', value: '' }] };
var configFunctionTree = { type: 'op', op: 'gt', children: [{ type: 'arg', key: '' }, { type: 'const', valueType: 'number', value: '0' }] };
var configFunctionArguments = [];
var configFunctionEditingId = null;

var configComplexOperations = [
    ['and', 'И'], ['or', 'ИЛИ'], ['not', 'НЕ'],
    ['eq', '='], ['ne', '≠'], ['gt', '>'], ['gte', '≥'], ['lt', '<'], ['lte', '≤'], ['in', 'входит в'],
    ['add', '+'], ['sub', '−'], ['mul', '×'], ['div', '÷'], ['abs', 'Модуль'],
    ['min', 'Минимум'], ['max', 'Максимум'], ['if', 'Если'], ['ratio_in_range', 'Отношение в диапазоне']
];

function configComplexArity(op) {
    if (op === 'and' || op === 'or' || op === 'min' || op === 'max') return null;
    if (op === 'not' || op === 'abs') return 1;
    if (op === 'if') return 3;
    if (op === 'ratio_in_range') return 4;
    return 2;
}

function newComplexNode() {
    return { type: 'param', key: '' };
}

function configComplexRoot(isFunction) {
    return isFunction
        ? { type: 'op', op: 'gt', children: [{ type: 'arg', key: '' }, { type: 'const', valueType: 'number', value: '0' }] }
        : { type: 'op', op: 'gte', children: [{ type: 'param', key: '' }, { type: 'const', valueType: 'number', value: '' }] };
}

function expressionToComplexNode(expression) {
    if (!expression || typeof expression !== 'object') return newComplexNode();
    if (Object.prototype.hasOwnProperty.call(expression, 'param')) return { type: 'param', key: expression.param };
    if (Object.prototype.hasOwnProperty.call(expression, 'slot_param')) {
        return { type: 'slot_param', slot: expression.slot_param.slot, paramId: Number(expression.slot_param.param_id) };
    }
    if (Object.prototype.hasOwnProperty.call(expression, 'total_weight')) return { type: 'total_weight' };
    if (Object.prototype.hasOwnProperty.call(expression, 'arg')) return { type: 'arg', key: expression.arg };
    if (Object.prototype.hasOwnProperty.call(expression, 'const')) {
        var value = expression.const;
        var firstItem = Array.isArray(value) ? value[0] : undefined;
        var listType = typeof firstItem === 'boolean' ? 'boolean' : typeof firstItem === 'number' ? 'number' : 'text';
        var valueType = Array.isArray(value) ? 'list-' + listType : typeof value === 'boolean' ? 'boolean' : typeof value === 'number' ? 'number' : 'text';
        return { type: 'const', valueType: valueType, value: Array.isArray(value) ? value.join('\n') : String(value) };
    }
    if (Object.prototype.hasOwnProperty.call(expression, 'call')) {
        return { type: 'call', functionId: Number(expression.call), children: (expression.args || []).map(expressionToComplexNode) };
    }
    if (expression.op && Array.isArray(expression.args)) {
        return { type: 'op', op: expression.op, children: expression.args.map(expressionToComplexNode) };
    }
    return newComplexNode();
}

function getComplexNode(root, path) {
    if (!path) return root;
    return path.split('.').map(Number).reduce(function (node, index) { return node.children[index]; }, root);
}

function complexTypeOptions(isFunctionBody, selectedType) {
    var labels = { param: 'Параметр', const: 'Константа', op: 'Операция', call: 'Вызов функции', arg: 'Формальный аргумент',
        slot_param: 'Параметр компонента', total_weight: 'Вес сборки' };
    return (isFunctionBody ? ['arg', 'const', 'op', 'call'] : ['param', 'slot_param', 'total_weight', 'const', 'op', 'call']).map(function (type) {
        return '<option value="' + type + '"' + (type === selectedType ? ' selected' : '') + '>' + labels[type] + '</option>';
    }).join('');
}

function renderComplexNode(node, path, isFunctionBody) {
    node.children = Array.isArray(node.children) ? node.children : [];
    var typeSelect = '<select data-cx-type="' + path + '">' + complexTypeOptions(isFunctionBody, node.type) + '</select>';
    var controls = typeSelect;
    if (node.type === 'param') {
        controls += '<select data-cx-param="' + path + '"><option value="">— Параметр —</option>' +
            configState.template.map(function (parameter) {
                return '<option value="' + escapeHtml(parameter.key) + '"' + (node.key === parameter.key ? ' selected' : '') + '>' + escapeHtml(parameter.label) + '</option>';
            }).join('') + '</select>';
    } else if (node.type === 'arg') {
        controls += '<select data-cx-arg="' + path + '"><option value="">— Аргумент —</option>' +
            configFunctionArguments.map(function (argument) {
                return '<option value="' + escapeHtml(argument.key) + '"' + (node.key === argument.key ? ' selected' : '') + '>' + escapeHtml(argument.label || argument.key) + '</option>';
            }).join('') + '</select>';
    } else if (node.type === 'slot_param') {
        controls += '<select data-cx-slot="' + path + '"><option value="">— Позиция —</option>' +
            configState.slots.map(function (slot) {
                return '<option value="' + escapeHtml(slot.key) + '"' + (node.slot === slot.key ? ' selected' : '') + '>' + escapeHtml(slot.label) + '</option>';
            }).join('') + '</select>';
        var slot = configSlotByKey(node.slot);
        var slotParams = slot && slot.parameters ? slot.parameters : [];
        controls += '<select data-cx-slot-param="' + path + '"><option value="">— Параметр —</option>' +
            slotParams.map(function (p) {
                return '<option value="' + p.param_id + '"' + (Number(node.paramId) === Number(p.param_id) ? ' selected' : '') + '>' +
                    escapeHtml(p.name) + (p.unit_symbol ? ' (' + escapeHtml(p.unit_symbol) + ')' : '') + '</option>';
            }).join('') + '</select>';
    } else if (node.type === 'total_weight') {
        controls += '<span class="muted">сумма весов выбранных компонентов, кг</span>';
    } else if (node.type === 'const') {
        controls += '<select data-cx-const-type="' + path + '">' +
            ['number', 'text', 'boolean', 'list-number', 'list-text', 'list-boolean'].map(function (type) {
                var labels = { number: 'Число', text: 'Текст', boolean: 'Да/нет', 'list-number': 'Список чисел', 'list-text': 'Список текста', 'list-boolean': 'Список да/нет' };
                return '<option value="' + type + '"' + (node.valueType === type ? ' selected' : '') + '>' + labels[type] + '</option>';
            }).join('') + '</select>';
        if (node.valueType === 'boolean') {
            controls += '<select data-cx-value="' + path + '"><option value="">— Значение —</option><option value="true"' + (node.value === 'true' ? ' selected' : '') + '>Да</option><option value="false"' + (node.value === 'false' ? ' selected' : '') + '>Нет</option></select>';
        } else if (node.valueType === 'list-number' || node.valueType === 'list-text' || node.valueType === 'list-boolean') {
            controls += '<textarea data-cx-value="' + path + '" rows="2" placeholder="Одно значение в строке">' + escapeHtml(node.value || '') + '</textarea>';
        } else {
            controls += '<input data-cx-value="' + path + '" type="' + (node.valueType === 'number' ? 'number' : 'text') + '"' + (node.valueType === 'number' ? ' step="any"' : '') + ' value="' + escapeHtml(node.value || '') + '" placeholder="Значение">';
        }
    } else if (node.type === 'op') {
        controls += '<select data-cx-op="' + path + '">' + configComplexOperations.map(function (item) {
            return '<option value="' + item[0] + '"' + (node.op === item[0] ? ' selected' : '') + '>' + item[1] + '</option>';
        }).join('') + '</select>';
    } else if (node.type === 'call') {
        var availableFunctions = configState.functions.filter(function (fn) { return !isFunctionBody || fn.id !== configFunctionEditingId; });
        controls += '<select data-cx-function="' + path + '"><option value="">— Функция —</option>' + availableFunctions.map(function (fn) {
            return '<option value="' + fn.id + '"' + (Number(node.functionId) === fn.id ? ' selected' : '') + '>' + escapeHtml(fn.name) + '</option>';
        }).join('') + '</select>';
    }

    var children = '';
    if (node.type === 'op' || node.type === 'call') {
        children = '<div class="config-complex-children">' + node.children.map(function (child, index) {
            var childPath = path ? path + '.' + index : String(index);
            var removable = node.type === 'op' && configComplexArity(node.op) === null && node.children.length > 2;
            return '<div class="config-complex-child">' + renderComplexNode(child, childPath, isFunctionBody) +
                (removable ? '<button type="button" class="danger" data-cx-remove="' + childPath + '">Убрать</button>' : '') + '</div>';
        }).join('') + '</div>';
        if (node.type === 'op' && configComplexArity(node.op) === null) {
            children += '<button type="button" data-cx-add="' + path + '">Добавить аргумент</button>';
        }
    }
    return '<div class="config-complex-node"><div class="config-complex-controls">' + controls + '</div>' + children + '</div>';
}

function renderConfigComplexEditors() {
    document.getElementById('configComplexEditor').innerHTML = renderComplexNode(configComplexTree, '', false);
    document.getElementById('configFunctionExpression').innerHTML = renderComplexNode(configFunctionTree, '', true);
}

function replaceComplexNode(isFunctionBody, path, replacement) {
    if (!path) {
        if (isFunctionBody) configFunctionTree = replacement;
        else configComplexTree = replacement;
        return;
    }
    var root = isFunctionBody ? configFunctionTree : configComplexTree;
    var indexes = path.split('.').map(Number);
    var index = indexes.pop();
    var parent = getComplexNode(root, indexes.join('.'));
    parent.children[index] = replacement;
}

function resizeComplexChildren(node) {
    var arity = node.type === 'op' ? configComplexArity(node.op) : null;
    if (arity !== null) {
        node.children = Array.from({ length: arity }, function (_, index) { return node.children[index] || newComplexNode(); });
    } else if (node.type === 'op') {
        while (node.children.length < 2) node.children.push(newComplexNode());
    } else if (node.type === 'call') {
        var fn = configState.functions.find(function (item) { return item.id === Number(node.functionId); });
        node.children = fn ? Array.from({ length: fn.arguments.length }, function (_, index) {
            return node.children[index] || newComplexNode();
        }) : [];
    }
}

function complexNodeExpression(node, isFunctionBody, depth) {
    if (!node || depth > 32) throw new Error('Проверьте выражение: превышена вложенность');
    if (node.type === 'param') {
        var parameter = configState.template.find(function (item) { return item.key === node.key; });
        if (!parameter || isFunctionBody) throw new Error('Выберите существующий параметр изделия');
        return { expression: { param: parameter.key }, resultType: _CONFIG_TYPE_MAP[parameter.type] };
    }
    if (node.type === 'arg') {
        var formal = configFunctionArguments.find(function (item) { return item.key === node.key; });
        if (!formal || !isFunctionBody) throw new Error('Выберите формальный аргумент');
        return { expression: { arg: formal.key }, resultType: _CONFIG_TYPE_MAP[formal.type] };
    }
    if (node.type === 'slot_param') {
        if (isFunctionBody) throw new Error('Параметр компонента допустим только в правилах изделия');
        var slot = configSlotByKey(node.slot);
        if (!slot) throw new Error('Выберите позицию сборки');
        var slotParam = (slot.parameters || []).find(function (p) { return Number(p.param_id) === Number(node.paramId); });
        if (!slotParam) throw new Error('Выберите параметр компонента');
        return { expression: { slot_param: { slot: slot.key, param_id: Number(slotParam.param_id) } }, resultType: _SLOT_PARAM_TYPE_MAP[slotParam.value_type] || 'text' };
    }
    if (node.type === 'total_weight') {
        if (isFunctionBody) throw new Error('Вес сборки допустим только в правилах изделия');
        return { expression: { total_weight: {} }, resultType: 'number' };
    }
    if (node.type === 'const') {
        if (node.valueType === 'number') {
            if (node.value === '' || !isFinite(Number(node.value))) throw new Error('Введите корректную числовую константу');
            return { expression: { const: Number(node.value) }, resultType: 'number' };
        }
        if (node.valueType === 'boolean') {
            if (node.value !== 'true' && node.value !== 'false') throw new Error('Выберите значение логической константы');
            return { expression: { const: node.value === 'true' }, resultType: 'boolean' };
        }
        if (node.valueType && node.valueType.indexOf('list-') === 0) {
            var listType = node.valueType.slice(5);
            var list = String(node.value || '').split(/\r?\n/).map(function (value) { return value.trim(); }).filter(Boolean).map(function (value) {
                if (listType === 'number') {
                    if (!isFinite(Number(value))) throw new Error('Все значения списка должны быть числами');
                    return Number(value);
                }
                if (listType === 'boolean') {
                    if (value !== 'true' && value !== 'false') throw new Error('В списке используйте true или false');
                    return value === 'true';
                }
                return value;
            });
            if (!list.length) throw new Error('Добавьте значения в список');
            return { expression: { const: list }, resultType: 'list-' + listType };
        }
        return { expression: { const: String(node.value || '') }, resultType: 'text' };
    }
    if (node.type === 'call') {
        var fn = configState.functions.find(function (item) { return item.id === Number(node.functionId); });
        if (!fn || isFunctionBody && fn.id === configFunctionEditingId) throw new Error('Выберите доступную функцию');
        if (node.children.length !== fn.arguments.length) throw new Error('Количество аргументов функции изменилось');
        var callArgs = node.children.map(function (child, index) {
            var built = complexNodeExpression(child, isFunctionBody, depth + 1);
            if (built.resultType !== _CONFIG_TYPE_MAP[fn.arguments[index].type]) throw new Error('Проверьте тип аргумента «' + fn.arguments[index].label + '»');
            return built.expression;
        });
        return { expression: { call: fn.id, args: callArgs }, resultType: fn.return_type };
    }
    if (node.type !== 'op' || !Array.isArray(node.children)) throw new Error('Выберите тип узла выражения');
    var op = node.op;
    var values = node.children.map(function (child) { return complexNodeExpression(child, isFunctionBody, depth + 1); });
    var types = values.map(function (item) { return item.resultType; });
    var arity = configComplexArity(op);
    if (!configComplexOperations.some(function (item) { return item[0] === op; }) ||
        arity !== null && values.length !== arity || arity === null && values.length < 2) {
        throw new Error('Укажите все аргументы операции «' + op + '»');
    }
    var resultType;
    if (op === 'and' || op === 'or' || op === 'not') {
        if (types.some(function (type) { return type !== 'boolean'; })) throw new Error('Операции И/ИЛИ/НЕ требуют логических значений');
        resultType = 'boolean';
    } else if (['eq', 'ne', 'gt', 'gte', 'lt', 'lte'].indexOf(op) >= 0) {
        if (types[0] !== types[1] || types[0].indexOf('list') === 0 || ['gt', 'gte', 'lt', 'lte'].indexOf(op) >= 0 && types[0] !== 'number') {
            throw new Error('Проверьте типы сравниваемых значений');
        }
        resultType = 'boolean';
    } else if (op === 'in') {
        if (types[1].indexOf('list-') !== 0 || types[0] !== types[1].slice(5)) throw new Error('Для «входит в» нужен список того же типа, что и значение');
        resultType = 'boolean';
    } else if (op === 'if') {
        if (types[0] !== 'boolean' || types[1] !== types[2]) throw new Error('Для «Если» нужны логическое условие и два значения одного типа');
        resultType = types[1];
    } else if (['gt', 'gte', 'lt', 'lte', 'ratio_in_range'].indexOf(op) >= 0) {
        if (types.some(function (type) { return type !== 'number'; })) throw new Error('Операция требует числовые аргументы');
        resultType = 'boolean';
    } else {
        if (types.some(function (type) { return type !== 'number'; })) throw new Error('Арифметическая операция требует числа');
        resultType = 'number';
    }
    return { expression: { op: op, args: values.map(function (item) { return item.expression; }) }, resultType: resultType };
}

var _CONFIG_TYPE_MAP = { number: 'number', integer: 'number', text: 'text', enum: 'text', boolean: 'boolean' };

function buildComplexExpression(isFunctionBody) {
    try {
        return complexNodeExpression(isFunctionBody ? configFunctionTree : configComplexTree, isFunctionBody, 0);
    } catch (error) {
        return { error: error.message };
    }
}

function bindComplexEditor(container, isFunctionBody) {
        container.addEventListener('change', function (event) {
            var target = event.target;
            var root = isFunctionBody ? configFunctionTree : configComplexTree;
            if (target.dataset.cxType !== undefined) {
                var defaults = {
                    param: { type: 'param', key: '' },
                    arg: { type: 'arg', key: '' },
                    slot_param: { type: 'slot_param', slot: '', paramId: null },
                    total_weight: { type: 'total_weight' },
                    const: { type: 'const', valueType: 'number', value: '' },
                    op: { type: 'op', op: 'eq', children: [newComplexNode(), newComplexNode()] },
                    call: { type: 'call', functionId: null, children: [] }
                };
                replaceComplexNode(isFunctionBody, target.dataset.cxType, JSON.parse(JSON.stringify(defaults[target.value])));
                renderConfigComplexEditors();
                return;
            }
            if (target.dataset.cxOp !== undefined) {
                var operationNode = getComplexNode(root, target.dataset.cxOp);
                operationNode.op = target.value;
                resizeComplexChildren(operationNode);
                renderConfigComplexEditors();
                return;
            }
            if (target.dataset.cxFunction !== undefined) {
                var callNode = getComplexNode(root, target.dataset.cxFunction);
                callNode.functionId = target.value ? Number(target.value) : null;
                resizeComplexChildren(callNode);
                renderConfigComplexEditors();
                return;
            }
            if (target.dataset.cxParam !== undefined) getComplexNode(root, target.dataset.cxParam).key = target.value;
            if (target.dataset.cxArg !== undefined) getComplexNode(root, target.dataset.cxArg).key = target.value;
            if (target.dataset.cxSlot !== undefined) {
                var slotNode = getComplexNode(root, target.dataset.cxSlot);
                slotNode.slot = target.value;
                slotNode.paramId = null;
                renderConfigComplexEditors();
                return;
            }
            if (target.dataset.cxSlotParam !== undefined) {
                getComplexNode(root, target.dataset.cxSlotParam).paramId = target.value ? Number(target.value) : null;
                return;
            }
            if (target.dataset.cxConstType !== undefined) {
                var constant = getComplexNode(root, target.dataset.cxConstType);
                constant.valueType = target.value;
                constant.value = target.value === 'boolean' ? 'false' : '';
                renderConfigComplexEditors();
                return;
            }
            if (target.dataset.cxValue !== undefined) getComplexNode(root, target.dataset.cxValue).value = target.value;
        });
        container.addEventListener('input', function (event) {
            var target = event.target;
            if (target.dataset.cxValue === undefined) return;
            getComplexNode(isFunctionBody ? configFunctionTree : configComplexTree, target.dataset.cxValue).value = target.value;
        });
        container.addEventListener('click', function (event) {
            var add = event.target.closest('[data-cx-add]');
            if (add) {
                getComplexNode(isFunctionBody ? configFunctionTree : configComplexTree, add.dataset.cxAdd).children.push(newComplexNode());
                renderConfigComplexEditors();
                return;
            }
            var remove = event.target.closest('[data-cx-remove]');
            if (!remove) return;
            var path = remove.dataset.cxRemove.split('.');
            var index = Number(path.pop());
            var parent = getComplexNode(isFunctionBody ? configFunctionTree : configComplexTree, path.join('.'));
            if (parent.children.length > 2) parent.children.splice(index, 1);
            renderConfigComplexEditors();
        });
}

function renderConfigFunctionArguments() {
        document.getElementById('configFunctionArguments').innerHTML = configFunctionArguments.map(function (argument, index) {
            return '<div class="config-function-argument" data-argument-index="' + index + '">' +
                '<input data-function-arg-key="' + index + '" value="' + escapeHtml(argument.key || '') + '" placeholder="Ключ, например x">' +
                '<input data-function-arg-label="' + index + '" value="' + escapeHtml(argument.label || '') + '" placeholder="Название аргумента">' +
                '<select data-function-arg-type="' + index + '">' +
                [['number', 'Число'], ['integer', 'Целое'], ['text', 'Текст'], ['boolean', 'Логическое']].map(function (item) {
                    return '<option value="' + item[0] + '"' + (argument.type === item[0] ? ' selected' : '') + '>' + item[1] + '</option>';
                }).join('') + '</select>' +
                '<button type="button" class="danger" data-remove-function-arg="' + index + '">Убрать</button></div>';
        }).join('') || '<p class="muted">У функции пока нет аргументов</p>';
}

function openConfigFunctionEditor(fn) {
        var form = document.getElementById('configFunctionForm');
        configFunctionEditingId = fn ? fn.id : null;
        configFunctionArguments = fn ? fn.arguments.map(function (argument) { return Object.assign({}, argument); }) : [];
        configFunctionTree = fn ? expressionToComplexNode(fn.expression) : configComplexRoot(true);
        document.getElementById('configFunctionTitle').textContent = fn ? 'Изменить функцию' : 'Новая функция';
        document.getElementById('configFunctionName').value = fn ? fn.name : '';
        document.getElementById('configFunctionReturnType').value = fn ? fn.return_type : 'boolean';
        form.hidden = false;
        renderConfigFunctionArguments();
        renderConfigComplexEditors();
        form.scrollIntoView({ behavior: 'smooth', block: 'center' });
}

function closeConfigFunctionEditor() {
        configFunctionEditingId = null;
        document.getElementById('configFunctionForm').hidden = true;
        configFunctionArguments = [];
        configFunctionTree = configComplexRoot(true);
}

var CONFIG_EXPRESSION_PRECEDENCE = {
    or: 1, and: 2, not: 3,
    eq: 4, ne: 4, gt: 4, gte: 4, lt: 4, lte: 4, in: 4,
    add: 5, sub: 5, mul: 6, div: 6, abs: 7
};
var CONFIG_EXPRESSION_SYMBOLS = {
    eq: '=', ne: '≠', gt: '>', gte: '≥', lt: '<', lte: '≤',
    add: '+', sub: '−', mul: '×', div: '÷'
};

function configConstantText(value) {
    if (typeof value === 'number') return formatNumber(value);
    if (typeof value === 'boolean') return value ? 'да' : 'нет';
    if (Array.isArray(value)) return value.map(configConstantText).join(', ');
    return '«' + String(value) + '»';
}

function complexExpressionDescription(expression, formalArguments) {
    return complexExpressionText(expression, formalArguments).text;
}

function configParameterName(paramId) {
    var id = Number(paramId);
    var found = (configState.parameters || []).find(function (p) { return Number(p.id) === id; });
    return found ? found.name : 'параметр ' + paramId;
}

// Какие слоты и параметры должны существовать в шаблоне, чтобы правило сработало
function expressionRequirements(expression) {
    var slots = {}, params = {};
    (function walk(node) {
        if (!node || typeof node !== 'object') return;
        if (node.slot_param && node.slot_param.slot) slots[node.slot_param.slot] = true;
        if (typeof node.param === 'string' && node.param) params[node.param] = true;
        (node.args || []).forEach(walk);
    })(expression);
    return { slots: Object.keys(slots), params: Object.keys(params) };
}

function ruleRequirementsText(expression) {
    var req = expressionRequirements(expression);
    var parts = [];
    if (req.slots.length) parts.push('слоты: ' + req.slots.join(', '));
    if (req.params.length) parts.push('параметры: ' + req.params.join(', '));
    return parts.join('; ');
}

// Выражение в инфиксной записи с учётом приоритетов: a × b ÷ 100 ≤ 0,6
function complexExpressionText(expression, formalArguments) {
    if (!expression || typeof expression !== 'object') return { text: 'выражение', precedence: 8 };
    if (Object.prototype.hasOwnProperty.call(expression, 'param')) {
        var parameter = configState.template.find(function (item) { return item.key === expression.param; });
        return { text: parameter ? parameter.label : expression.param, precedence: 8 };
    }
    if (Object.prototype.hasOwnProperty.call(expression, 'slot_param')) {
        var slot = configSlotByKey(expression.slot_param.slot);
        var slotParam = slot && (slot.parameters || []).find(function (p) { return Number(p.param_id) === Number(expression.slot_param.param_id); });
        var slotParamName = slotParam ? slotParam.name : configParameterName(expression.slot_param.param_id);
        var slotName = slot ? slot.label : expression.slot_param.slot;
        return { text: slotName + '.' + slotParamName, precedence: 8 };
    }
    if (Object.prototype.hasOwnProperty.call(expression, 'total_weight')) return { text: 'Вес сборки', precedence: 8 };
    if (Object.prototype.hasOwnProperty.call(expression, 'arg')) {
        var argument = (formalArguments || configFunctionArguments).find(function (item) { return item.key === expression.arg; });
        return { text: argument ? argument.label : expression.arg, precedence: 8 };
    }
    if (Object.prototype.hasOwnProperty.call(expression, 'const')) {
        return { text: configConstantText(expression.const), precedence: 8 };
    }
    if (Object.prototype.hasOwnProperty.call(expression, 'call')) {
        var fn = configState.functions.find(function (item) { return item.id === Number(expression.call); });
        var callArgs = (expression.args || []).map(function (item) { return complexExpressionText(item, formalArguments).text; });
        return { text: (fn ? fn.name : 'Функция') + '(' + callArgs.join(', ') + ')', precedence: 8 };
    }

    var op = expression.op;
    var rawArgs = expression.args || [];
    var args = rawArgs.map(function (item) { return complexExpressionText(item, formalArguments); });
    var texts = args.map(function (item) { return item.text; });

    if (op === 'and' || op === 'or') {
        var parts = args.map(function (item, index) {
            var nested = (rawArgs[index] || {}).op;
            var wrap = (nested === 'and' || nested === 'or') && nested !== op;
            return wrap ? '(' + item.text + ')' : item.text;
        });
        return { text: parts.join(op === 'and' ? ' И ' : ' ИЛИ '), precedence: op === 'and' ? 2 : 1 };
    }
    if (op === 'not') return { text: 'НЕ (' + texts[0] + ')', precedence: 3 };
    if (op === 'abs') return { text: '|' + texts[0] + '|', precedence: 7 };
    if (op === 'in' && args.length === 2) {
        var left = args[0].precedence < 4 ? '(' + texts[0] + ')' : texts[0];
        var listValue = rawArgs[1] && rawArgs[1].const;
        var right = Array.isArray(listValue)
            ? '{' + listValue.map(function (value) { return typeof value === 'string' ? value : configConstantText(value); }).join(', ') + '}'
            : texts[1];
        return { text: left + ' ∈ ' + right, precedence: 4 };
    }
    if (Object.prototype.hasOwnProperty.call(CONFIG_EXPRESSION_SYMBOLS, op) && args.length === 2) {
        var precedence = CONFIG_EXPRESSION_PRECEDENCE[op];
        var needLeft = args[0].precedence < precedence;
        var needRight = args[1].precedence < precedence ||
            (args[1].precedence === precedence && (op === 'sub' || op === 'div' || precedence === 4));
        return {
            text: (needLeft ? '(' + texts[0] + ')' : texts[0]) + ' ' + CONFIG_EXPRESSION_SYMBOLS[op] + ' ' +
                (needRight ? '(' + texts[1] + ')' : texts[1]),
            precedence: precedence
        };
    }
    if (op === 'ratio_in_range' && args.length === 4) {
        return { text: texts[0] + ' ÷ ' + texts[1] + ' ∈ [' + texts[2] + '; ' + texts[3] + ']', precedence: 4 };
    }
    var functions = { if: 'если', min: 'мин', max: 'макс' };
    if (functions[op]) return { text: functions[op] + '(' + texts.join(', ') + ')', precedence: 8 };
    return { text: (op || 'операция') + '(' + texts.join(', ') + ')', precedence: 8 };
}

function isConfigRuleEditable(expression) {
    return !!expression && typeof expression === 'object';
}

function setConfigRuleEditMode(rule) {
    configRuleEditingId = rule ? rule.id : null;
    document.getElementById('configRuleName').value = rule ? rule.name : '';
    document.getElementById('configRuleDescription').value = rule ? (rule.description || '') : '';
    document.getElementById('configRuleSubmit').textContent = rule ? 'Сохранить правило' : 'Добавить правило';
    document.getElementById('configRuleCancelEdit').hidden = !rule;

    if (!rule) {
        configRuleTree = newConfigRuleGroup();
        configComplexTree = configComplexRoot(false);
        configComplexDraftInitialized = false;
        setConfigRuleMode('simple');
        renderConfigRuleConditions();
        return;
    }

    configRuleTree = expressionToConfigRuleNode(rule.expression);
    if (configRuleTree) {
        configComplexDraftInitialized = false;
        setConfigRuleMode('simple');
        if (configRuleTree.type === 'condition') configRuleTree = { type: 'group', op: 'and', children: [configRuleTree] };
    } else {
        configComplexTree = expressionToComplexNode(rule.expression);
        configComplexDraftInitialized = true;
        setConfigRuleMode('complex');
    }
    renderConfigRuleConditions();
    document.getElementById('configRuleForm').scrollIntoView({ behavior: 'smooth', block: 'center' });
}

function renderConfigVariants(variants) {
    configState.variants = variants;
    document.getElementById('configVariants').innerHTML = renderTable([
        { title: '№', render: function (variant) { return escapeHtml(String(variant.id)); } },
        { title: 'Параметры', render: function (variant) {
            var parameters = Object.keys(variant.parameters || {}).map(function (key) {
                var parameter = configState.template.find(function (item) { return item.key === key; });
                var value = variant.parameters[key];
                return escapeHtml(parameter ? parameter.label : key) + ': ' + escapeHtml(value === null ? '—' : typeof value === 'object' ? JSON.stringify(value) : String(value));
            });
            return parameters.length ? parameters.join('; ') : '—';
        } },
        { title: 'Компоненты', render: function (variant) {
            var components = variant.components || [];
            if (!components.length) return '<span class="muted">—</span>';
            return components.map(function (c) { return escapeHtml(c.slot_label) + ': ' + escapeHtml(c.component_name) + ' ×' + formatNumber(c.quantity); }).join('; ');
        } },
        { title: 'Создан', render: function (variant) { return escapeHtml(new Date(variant.created_at).toLocaleString('ru-RU')); } },
        { title: 'Действия', render: function (variant) {
            return '<button type="button" data-variant-bom="' + variant.id + '">Спецификация</button> ' +
                '<button type="button" data-variant-materials="' + variant.id + '">Материалы</button> ' +
                '<button type="button" class="danger" data-delete-variant="' + variant.id + '"' +
                (variant.used_in_order ? ' disabled title="Вариант используется в заказе"' : '') + '>Удалить</button>';
        } }
    ], variants, 'Для этого изделия ещё не созданы варианты исполнения');
    if (typeof renderOrderEditContext === 'function') renderOrderEditContext();
}

document.getElementById('configVariants').addEventListener('click', function (e) {
    var bomBtn = e.target.closest('[data-variant-bom]');
    if (bomBtn) { showVariantBom(Number(bomBtn.dataset.variantBom)); return; }
    var matBtn = e.target.closest('[data-variant-materials]');
    if (matBtn) { showVariantMaterials(Number(matBtn.dataset.variantMaterials), 1); return; }
    var button = e.target.closest('[data-delete-variant]');
    if (!button || button.disabled) return;
    var variantId = button.dataset.deleteVariant;
    if (!confirm('Удалить вариант исполнения №' + variantId + '? Это действие нельзя отменить.')) return;
    var productId = Number(document.getElementById('configProductSelect').value);
    apiRequest('/api/configuration/variants/' + variantId + '/delete/', 'DELETE').then(function () {
        showMessage('Вариант исполнения №' + variantId + ' удалён');
        return Promise.all([loadConfigVariants(productId), loadConfigTemplates()]);
    }).catch(function (error) { showMessage(error.message, 'error'); });
});

function loadConfigVariants(productId) {
    if (!productId) {
        renderConfigVariants([]);
        return Promise.resolve();
    }
    return apiRequest('/api/configuration/variants/?product_id=' + encodeURIComponent(productId)).then(function (variants) {
        if (document.getElementById('configProductSelect').value === String(productId)) renderConfigVariants(variants);
    }).catch(function (error) { showMessage(error.message, 'error'); });
}

function loadConfigProduct(productId) {
    configState.variantId = null;
    if (configRuleEditingId !== null) setConfigRuleEditMode(null);
    if (!document.getElementById('configFunctionForm').hidden) closeConfigFunctionEditor();
    if (!productId) { configState.template = []; configState.rules = []; configState.slots = []; configState.components = {}; configState.slotCandidates = {}; configState.checkReport = null; configState.hasTemplate = false; configRuleTree = newConfigRuleGroup(); renderConfigParameters(); renderConfigRules(); renderConfigRuleConditions(); renderConfigSlots(); renderConfigComponents(); renderConfigCheckReport(null); renderConfigVariants([]); document.getElementById('configVariantDocs').innerHTML = ''; return loadConfigurationFunctions(); }
    return Promise.all([
        apiRequest('/api/configuration/' + productId + '/'),
        apiRequest('/api/configuration/variants/?product_id=' + encodeURIComponent(productId))
    ]).then(function (results) {
        if (document.getElementById('configProductSelect').value !== String(productId)) return;
        var data = results[0];
        configState.template = data.template || [];
        configState.hasTemplate = data.has_template;
        var settings = document.querySelector('.config-settings');
        if (settings && !data.has_template) settings.open = true;
        configState.rules = data.rules;
        configState.functions = data.functions || [];
        configState.slots = data.slots || [];
        configState.values = {};
        configState.components = {};
        configState.checkReport = null;
        configRuleTree = newConfigRuleGroup();
        renderConfigParameters(); renderConfigRules(); renderConfigFunctions(); renderConfigRuleConditions();
        renderConfigSlots(); renderConfigComponents(); renderConfigCheckReport(null);
        document.getElementById('configVariantDocs').innerHTML = '';
        renderConfigVariants(results[1]);
        loadSlotCandidates().then(function () {
            if (document.getElementById('configProductSelect').value !== String(productId)) return;
            renderConfigComponents();
            runConfigCheck();
        });
    }).catch(function (error) { showMessage(error.message, 'error'); });
}

// ---------- слоты шаблона (скелетная спецификация) ----------

function renderConfigSlots() {
    var box = document.getElementById('configSlots');
    if (!configState.slots.length) { box.innerHTML = '<p class="muted">Слотов нет. Добавьте позиции сборки, чтобы собирать изделие из компонентов.</p>'; return; }
    box.innerHTML = configState.slots.map(function (slot, i) {
        return '<div class="form-row config-slot-row" data-slot-index="' + i + '">' +
            '<input data-slot-key="' + i + '" value="' + escapeHtml(slot.key || '') + '" placeholder="ключ (frame)"' + (slot.id ? ' readonly title="Ключ используется в правилах"' : '') + '>' +
            '<input data-slot-label="' + i + '" value="' + escapeHtml(slot.label || '') + '" placeholder="Название позиции">' +
            '<select data-slot-class="' + i + '">' + configClassOptions(slot.classifier_node_id) + '</select>' +
            '<label class="inline-label"><input type="checkbox" data-slot-required="' + i + '"' + (slot.is_required ? ' checked' : '') + '> Обязательный</label>' +
            '<label class="inline-label">Кол-во <input type="number" data-slot-quantity="' + i + '" min="0.000001" step="any" value="' + (slot.quantity != null ? slot.quantity : 1) + '"></label>' +
            '<button type="button" class="danger" data-remove-slot="' + i + '">Удалить</button></div>';
    }).join('');
    // Фиксируем ширину списков классов: подстановка отступов при открытии не должна менять размер ячейки
    box.querySelectorAll('select[data-slot-class]').forEach(function (select) {
        var width = Math.ceil(select.getBoundingClientRect().width);
        if (width > 0) select.style.width = width + 'px';
    });
    if (typeof applyReadOnlyFields === 'function') applyReadOnlyFields(box);
}

document.getElementById('configAddSlot').addEventListener('click', function () {
    if (!document.getElementById('configProductSelect').value) { showMessage('Сначала выберите изделие', 'error'); return; }
    configState.slots.push({ key: '', label: '', classifier_node_id: '', is_required: true, quantity: 1 });
    renderConfigSlots();
});

document.getElementById('configSlots').addEventListener('input', function (e) {
    var t = e.target, i;
    if (t.dataset.slotKey !== undefined) { i = Number(t.dataset.slotKey); configState.slots[i].key = t.value.trim(); }
    if (t.dataset.slotLabel !== undefined) { i = Number(t.dataset.slotLabel); configState.slots[i].label = t.value; }
    if (t.dataset.slotQuantity !== undefined) { i = Number(t.dataset.slotQuantity); configState.slots[i].quantity = t.value === '' ? 1 : Number(t.value); }
});

document.getElementById('configSlots').addEventListener('mousedown', function (e) {
    var select = e.target.closest ? e.target.closest('select[data-slot-class]') : null;
    if (select) setSlotClassOptionsIndent(select, true);
});

document.getElementById('configSlots').addEventListener('keydown', function (e) {
    if (!e.target.matches || !e.target.matches('select[data-slot-class]')) return;
    if (['ArrowDown', 'ArrowUp', 'Enter', ' ', 'Home', 'End'].indexOf(e.key) !== -1) {
        setSlotClassOptionsIndent(e.target, true);
    }
});

document.getElementById('configSlots').addEventListener('focusout', function (e) {
    if (e.target.matches && e.target.matches('select[data-slot-class]')) {
        setSlotClassOptionsIndent(e.target, false);
    }
});

document.getElementById('configSlots').addEventListener('change', function (e) {
    var t = e.target, i;
    if (t.dataset.slotClass !== undefined) {
        i = Number(t.dataset.slotClass);
        configState.slots[i].classifier_node_id = t.value ? Number(t.value) : '';
        setSlotClassOptionsIndent(t, false);
    }
    if (t.dataset.slotRequired !== undefined) { i = Number(t.dataset.slotRequired); configState.slots[i].is_required = t.checked; }
});

document.getElementById('configSlots').addEventListener('click', function (e) {
    var btn = e.target.closest('[data-remove-slot]');
    if (!btn) return;
    configState.slots.splice(Number(btn.dataset.removeSlot), 1);
    renderConfigSlots();
});

// ---------- подбор компонентов и мгновенная проверка ----------

function loadSlotCandidates() {
    configState.slotCandidates = {};
    var slots = configState.slots.filter(function (slot) { return slot.classifier_node_id; });
    return Promise.all(slots.map(function (slot) {
        return apiRequest('/api/products/for-category/' + slot.classifier_node_id + '/filter/', 'POST', { filters: [] }).then(function (products) {
            configState.slotCandidates[slot.key] = products;
        }).catch(function () { configState.slotCandidates[slot.key] = []; });
    }));
}

function fitConfigComponentRows() {
    var box = document.getElementById('configComponents');
    if (!box) return;
    var rows = Array.prototype.slice.call(box.querySelectorAll('.config-component-row'));
    if (!rows.length) {
        box.style.removeProperty('--config-component-label-w');
        box.style.removeProperty('--config-component-select-w');
        return;
    }
    var maxLabel = 0, maxSelect = 0;
    rows.forEach(function (row) {
        var label = row.querySelector('label');
        var select = row.querySelector('select');
        if (label) {
            var range = document.createRange();
            range.selectNodeContents(label);
            maxLabel = Math.max(maxLabel, range.getBoundingClientRect().width);
        }
        if (select) {
            select.style.width = 'max-content';
            select.style.maxWidth = 'none';
            maxSelect = Math.max(maxSelect, select.getBoundingClientRect().width);
        }
    });
    rows.forEach(function (row) {
        var select = row.querySelector('select');
        if (select) { select.style.width = ''; select.style.maxWidth = ''; }
    });
    if (maxLabel > 0) box.style.setProperty('--config-component-label-w', Math.ceil(maxLabel + 4) + 'px');
    if (maxSelect > 0) box.style.setProperty('--config-component-select-w', Math.ceil(maxSelect) + 'px');
}

function renderConfigComponents() {
    var box = document.getElementById('configComponents');
    if (!configState.slots.length) {
        box.innerHTML = document.getElementById('configProductSelect').value
            ? '<p class="muted">Позиций сборки нет: добавьте слоты в блоке «Позиции сборки (слоты)» и сохраните шаблон.</p>'
            : '';
        box.style.removeProperty('--config-component-label-w');
        box.style.removeProperty('--config-component-select-w');
        return;
    }
    box.innerHTML = configState.slots.map(function (slot) {
        var candidates = configState.slotCandidates[slot.key] || [];
        var selected = configState.components[slot.key];
        var options = '<option value="">— Не выбрано —</option>' + candidates.map(function (p) {
            return '<option value="' + p.id + '"' + (String(selected) === String(p.id) ? ' selected' : '') + '>' +
                escapeHtml(p.name) + (p.designation ? ' (' + escapeHtml(p.designation) + ')' : '') + '</option>';
        }).join('');
        return '<div class="form-row config-component-row"><label>' + escapeHtml(slot.label) +
            (slot.is_required ? ' <span class="muted">(обязательно)</span>' : ' <span class="muted">(необязательно)</span>') +
            ' <span class="muted">' + escapeHtml(slot.classifier_node_name || '') + ', кол-во ' + escapeHtml(String(slot.quantity)) + '</span></label>' +
            '<select data-component-slot="' + escapeHtml(slot.key) + '">' + options + '</select></div>';
    }).join('');
    fitConfigComponentRows();
}

document.getElementById('configComponents').addEventListener('change', function (e) {
    var key = e.target.dataset.componentSlot;
    if (key === undefined) return;
    configState.components[key] = e.target.value ? Number(e.target.value) : null;
    clearOrderEditExistingSelection();
    runConfigCheck();
});

function collectConfigComponents() {
    var result = {};
    configState.slots.forEach(function (slot) {
        var value = configState.components[slot.key];
        if (value != null && value !== '') result[slot.key] = Number(value);
    });
    return result;
}

function runConfigCheck() {
    var productId = Number(document.getElementById('configProductSelect').value);
    if (!productId || !configState.hasTemplate) { renderConfigCheckReport(null); return Promise.resolve(); }
    return apiRequest('/api/configuration/check/', 'POST', {
        product_id: productId, parameters: collectConfigValues(), components: collectConfigComponents()
    }).then(function (report) {
        configState.checkReport = report;
        renderConfigCheckReport(report);
    }).catch(function (error) {
        configState.checkReport = null;
        renderConfigCheckReport(null);
        showMessage(error.message, 'error');
    });
}

function renderConfigCheckReport(report) {
    var badge = document.getElementById('configCheckBadge');
    var issuesBox = document.getElementById('configIssues');
    if (!report) { badge.innerHTML = ''; issuesBox.innerHTML = ''; return; }
    badge.innerHTML = report.valid
        ? '<p class="success">Конфигурация допустима</p>'
        : '<p class="error">Конфигурация не прошла проверку: нарушений — ' + report.issues.length + '</p>';
    issuesBox.innerHTML = report.issues.length ? '<ul class="config-issues">' + report.issues.map(function (issue) {
        var conflicts = (issue.slots || []).filter(function (s) { return s.component_name; }).map(function (s) {
            return escapeHtml(s.label || s.key) + ': ' + escapeHtml(s.component_name);
        }).join('; ');
        return '<li><strong>' + escapeHtml(issue.message) + '</strong>' +
            (issue.rule ? ' <span class="muted">[правило: ' + escapeHtml(issue.rule) + ']</span>' : '') +
            (conflicts ? '<div class="muted">Конфликтуют: ' + conflicts + '</div>' : '') +
            (issue.recommendation ? '<div class="muted">Рекомендация: ' + escapeHtml(issue.recommendation) + '</div>' : '') + '</li>';
    }).join('') + '</ul>' : '';
}

// ---------- документы варианта: спецификация и ведомость материалов ----------

function showVariantBom(variantId) {
    configState.docsVariantId = variantId;
    return apiRequest('/api/configuration/variants/' + variantId + '/bom/').then(function (data) {
        var rows = data.rows.map(function (r) {
            return { indent: new Array(r.lvl + 1).join('&nbsp;&nbsp;&nbsp;'), designation: r.designation, name: r.name,
                slot: r.slot_label || '', type: productTypeName(r.product_type_code), quantity: r.quantity, unit: r.unit };
        });
        document.getElementById('configVariantDocs').innerHTML = '<h4>Спецификация сборки варианта №' + variantId + '</h4>' +
            renderTable([
                { title: 'Компонент', render: function (r) { return r.indent + escapeHtml(r.name) + (r.designation ? ' <span class="muted">' + escapeHtml(r.designation) + '</span>' : ''); } },
                { title: 'Позиция', render: function (r) { return escapeHtml(r.slot); } },
                { title: 'Тип', render: function (r) { return escapeHtml(r.type); } },
                { title: 'Кол-во', num: true, render: function (r) { return formatNumber(r.quantity); } },
                { title: 'ЕИ', render: function (r) { return escapeHtml(r.unit || '—'); } }
            ], rows, 'Спецификация пуста');
    }).catch(function (error) { showMessage(error.message, 'error'); });
}

function showVariantMaterials(variantId, quantity) {
    configState.docsVariantId = variantId;
    var q = quantity || 1;
    return apiRequest('/api/configuration/variants/' + variantId + '/materials/?quantity=' + encodeURIComponent(q)).then(function (data) {
        document.getElementById('configVariantDocs').innerHTML = '<h4>Ведомость материалов варианта №' + variantId + '</h4>' +
            '<div class="form-row"><label>Количество изделий <input type="number" id="variantMaterialsQuantity" min="1" step="any" value="' + escapeHtml(String(data.quantity)) + '"></label>' +
            '<button type="button" data-recalc-materials="' + variantId + '">Пересчитать</button></div>' +
            renderTable([
                { title: 'Ресурс', render: function (r) { return escapeHtml(r.name) + (r.designation ? ' <span class="muted">' + escapeHtml(r.designation) + '</span>' : ''); } },
                { title: 'Класс', render: function (r) { return escapeHtml(r.class_name); } },
                { title: 'Кол-во', num: true, render: function (r) { return formatNumber(r.total_quantity); } },
                { title: 'ЕИ', render: function (r) { return escapeHtml(r.unit || '—'); } },
                { title: 'Стоимость', num: true, render: function (r) { return formatNumber(r.total_cost); } }
            ], data.rows, 'Материалов нет');
    }).catch(function (error) { showMessage(error.message, 'error'); });
}

document.getElementById('configVariantDocs').addEventListener('click', function (e) {
    var btn = e.target.closest('[data-recalc-materials]');
    if (!btn) return;
    var q = Number(document.getElementById('variantMaterialsQuantity').value);
    if (!isFinite(q) || q <= 0) { showMessage('Количество должно быть положительным числом', 'error'); return; }
    showVariantMaterials(Number(btn.dataset.recalcMaterials), q);
});

// ---------- правила по умолчанию ----------

function loadDefaultRules() {
    return apiRequest('/api/configuration/default-rules/').then(function (rules) {
        configState.defaultRules = rules;
        renderConfigDefaultRules();
    }).catch(function (error) { showMessage(error.message, 'error'); });
}

function renderConfigDefaultRules() {
    document.getElementById('configDefaultRules').innerHTML = renderTable([
        { title: 'Выбор', render: function (r) {
            return '<input type="checkbox" class="default-rule-pick" data-id="' + r.id + '" checked>';
        } },
        { title: 'Название', render: function (r) { return escapeHtml(r.name); } },
        { title: 'Выражение', className: 'function-text', render: function (r) { return escapeHtml(complexExpressionDescription(r.expression)); } },
        { title: 'Требования', className: 'function-text', render: function (r) {
            var text = ruleRequirementsText(r.expression);
            return text ? escapeHtml(text) : '<span class="muted">—</span>';
        } },
        { title: 'Рекомендация', render: function (r) { return escapeHtml(r.description || '—'); } },
        { title: 'Действия', className: 'action-cell', render: function (r) { return '<button type="button" class="danger" data-delete-default-rule="' + r.id + '">Удалить</button>'; } }
    ], configState.defaultRules, 'Библиотека правил по умолчанию пуста');
}

document.getElementById('configDefaultRules').addEventListener('click', function (e) {
    var btn = e.target.closest('[data-delete-default-rule]');
    if (!btn) return;
    var id = Number(btn.dataset.deleteDefaultRule);
    var rule = configState.defaultRules.find(function (r) { return r.id === id; });
    if (!rule || !confirm('Удалить правило «' + rule.name + '» из библиотеки?')) return;
    apiRequest('/api/configuration/default-rules/' + id + '/', 'DELETE').then(function () {
        showMessage('Правило удалено из библиотеки');
        loadDefaultRules();
    }).catch(function (error) { showMessage(error.message, 'error'); });
});

document.getElementById('configApplyDefaultRules').addEventListener('click', function () {
    var select = document.getElementById('configProductSelect');
    var productId = Number(select.value);
    if (!productId) { showMessage('Сначала выберите изделие в блоке «Изделие»', 'error'); return; }
    var picked = Array.prototype.slice.call(document.querySelectorAll('#configDefaultRules .default-rule-pick:checked'))
        .map(function (el) { return Number(el.getAttribute('data-id')); });
    if (!picked.length) { showMessage('Отметьте хотя бы одно правило из библиотеки', 'error'); return; }
    apiRequest('/api/configuration/default-rules/apply/', 'POST', { product_id: productId, rule_ids: picked }).then(function (data) {
        var message = data.created.length
            ? 'Применено правил: ' + data.created.length
            : 'Новых правил нет (уже применены или не подходят шаблону)';
        if (data.created_slots && data.created_slots.length) {
            message += '. Созданы слоты: ' + data.created_slots.map(function (slot) { return slot.key + ' (' + slot.label + ')'; }).join(', ');
        }
        showMessage(message);
        return loadConfigProduct(productId);
    }).catch(function (error) { showMessage(error.message, 'error'); });
});

// ---------- визуальный конструктор правил по умолчанию ----------

var defaultRuleRows = [];
var defaultRuleJoin = 'and';

function newDefaultOperand() {
    return { kind: 'param', key: '', slot: '', paramId: '', constType: 'number', value: '' };
}

function newDefaultRuleRow() {
    return { left: newDefaultOperand(), op: 'gte', right: newDefaultOperand() };
}

function defaultOperandOptions(operand, side, index) {
    var kinds = [['param', 'Параметр изделия'], ['slot_param', 'Параметр компонента'], ['total_weight', 'Вес сборки'], ['const', 'Константа']];
    var html = '<select data-def-row="' + index + '" data-def-side="' + side + '" data-def-field="kind">' + kinds.map(function (item) {
        return '<option value="' + item[0] + '"' + (operand.kind === item[0] ? ' selected' : '') + '>' + item[1] + '</option>';
    }).join('') + '</select>';
    if (operand.kind === 'param') {
        html += '<select data-def-row="' + index + '" data-def-side="' + side + '" data-def-field="key"><option value="">— Параметр —</option>' +
            configState.template.map(function (parameter) {
                return '<option value="' + escapeHtml(parameter.key) + '"' + (operand.key === parameter.key ? ' selected' : '') + '>' + escapeHtml(parameter.label) + '</option>';
            }).join('') + '</select>';
    } else if (operand.kind === 'slot_param') {
        html += '<select data-def-row="' + index + '" data-def-side="' + side + '" data-def-field="slot"><option value="">— Позиция —</option>' +
            configState.slots.map(function (slot) {
                return '<option value="' + escapeHtml(slot.key) + '"' + (operand.slot === slot.key ? ' selected' : '') + '>' + escapeHtml(slot.label) + '</option>';
            }).join('') + '</select>';
        var slot = configSlotByKey(operand.slot);
        var params = slot && slot.parameters ? slot.parameters : [];
        html += '<select data-def-row="' + index + '" data-def-side="' + side + '" data-def-field="paramId"><option value="">— Параметр —</option>' +
            params.map(function (parameter) {
                return '<option value="' + parameter.param_id + '"' + (String(operand.paramId) === String(parameter.param_id) ? ' selected' : '') + '>' +
                    escapeHtml(parameter.name) + (parameter.unit_symbol ? ' (' + escapeHtml(parameter.unit_symbol) + ')' : '') + '</option>';
            }).join('') + '</select>';
    } else if (operand.kind === 'total_weight') {
        html += '<span class="muted">сумма весов выбранных компонентов, кг</span>';
    } else {
        html += '<select data-def-row="' + index + '" data-def-side="' + side + '" data-def-field="constType">' +
            [['number', 'Число'], ['text', 'Текст'], ['list-number', 'Список чисел'], ['list-text', 'Список строк']].map(function (item) {
                return '<option value="' + item[0] + '"' + (operand.constType === item[0] ? ' selected' : '') + '>' + item[1] + '</option>';
            }).join('') + '</select>';
        if (operand.constType === 'list-number' || operand.constType === 'list-text') {
            html += '<textarea data-def-row="' + index + '" data-def-side="' + side + '" data-def-field="value" rows="2" placeholder="Одно значение в строке">' + escapeHtml(operand.value || '') + '</textarea>';
        } else {
            html += '<input data-def-row="' + index + '" data-def-side="' + side + '" data-def-field="value" type="' + (operand.constType === 'number' ? 'number' : 'text') + '"' +
                (operand.constType === 'number' ? ' step="any"' : '') + ' value="' + escapeHtml(operand.value || '') + '" placeholder="Значение">';
        }
    }
    return html;
}

function renderDefaultRuleRows() {
    var box = document.getElementById('configDefaultConditions');
    if (!defaultRuleRows.length) { box.innerHTML = '<p class="muted">Условий нет. Нажмите «Добавить условие».</p>'; return; }
    var operators = [['eq', '='], ['ne', '≠'], ['gt', '>'], ['gte', '≥'], ['lt', '<'], ['lte', '≤'], ['in', '∈']];
    box.innerHTML = defaultRuleRows.map(function (row, index) {
        return '<div class="config-rule-condition">' +
            defaultOperandOptions(row.left, 'left', index) +
            '<select data-def-row="' + index + '" data-def-field="op">' + operators.map(function (item) {
                return '<option value="' + item[0] + '"' + (row.op === item[0] ? ' selected' : '') + '>' + item[1] + '</option>';
            }).join('') + '</select>' +
            defaultOperandOptions(row.right, 'right', index) +
            '<button type="button" class="danger" data-def-remove="' + index + '">Убрать</button></div>';
    }).join('');
}

document.getElementById('configDefaultConditions').addEventListener('input', function (e) {
    var target = e.target;
    if (target.dataset.defRow === undefined || !target.dataset.defSide) return;
    defaultRuleRows[Number(target.dataset.defRow)][target.dataset.defSide][target.dataset.defField] = target.value;
});

document.getElementById('configDefaultConditions').addEventListener('change', function (e) {
    var target = e.target;
    if (target.dataset.defRow === undefined) return;
    var index = Number(target.dataset.defRow);
    if (target.dataset.defField === 'op') {
        defaultRuleRows[index].op = target.value;
        var right = defaultRuleRows[index].right;
        if (target.value === 'in' && !(right.kind === 'const' && right.constType.indexOf('list-') === 0)) {
            right.kind = 'const';
            right.constType = 'list-text';
            right.value = '';
        }
        renderDefaultRuleRows();
        return;
    }
    var operand = defaultRuleRows[index][target.dataset.defSide];
    operand[target.dataset.defField] = target.value;
    if (target.dataset.defField === 'kind') {
        if (operand.kind === 'slot_param') { operand.slot = operand.slot || ''; operand.paramId = ''; }
        if (operand.kind === 'const') { operand.constType = operand.constType || 'number'; }
    }
    if (target.dataset.defField === 'slot') operand.paramId = '';
    renderDefaultRuleRows();
});

document.getElementById('configDefaultConditions').addEventListener('click', function (e) {
    var btn = e.target.closest('[data-def-remove]');
    if (!btn) return;
    defaultRuleRows.splice(Number(btn.dataset.defRemove), 1);
    renderDefaultRuleRows();
});

function defaultOperandExpression(operand, label) {
    if (operand.kind === 'param') {
        if (!operand.key) return { error: 'Выберите параметр изделия (' + label + ')' };
        return { expression: { param: operand.key } };
    }
    if (operand.kind === 'slot_param') {
        if (!operand.slot || !operand.paramId) return { error: 'Выберите позицию и параметр компонента (' + label + ')' };
        return { expression: { slot_param: { slot: operand.slot, param_id: Number(operand.paramId) } } };
    }
    if (operand.kind === 'total_weight') return { expression: { total_weight: {} } };
    if (operand.constType === 'number') {
        var text = String(operand.value).trim();
        var number = Number(text);
        if (text === '' || !isFinite(number)) return { error: 'Введите число (' + label + ')' };
        return { expression: { const: number } };
    }
    if (operand.constType === 'text') {
        if (!String(operand.value).trim()) return { error: 'Введите значение (' + label + ')' };
        return { expression: { const: String(operand.value).trim() } };
    }
    var items = String(operand.value).split(/\r?\n/).map(function (item) { return item.trim(); }).filter(Boolean);
    if (!items.length) return { error: 'Введите список значений (' + label + ')' };
    if (operand.constType === 'list-number') {
        var numbers = items.map(Number);
        if (numbers.some(function (item) { return !isFinite(item); })) return { error: 'В списке должны быть числа (' + label + ')' };
        return { expression: { const: numbers } };
    }
    return { expression: { const: items } };
}

function buildDefaultRuleExpression() {
    if (!defaultRuleRows.length) return { error: 'Добавьте хотя бы одно условие' };
    var parts = [];
    for (var i = 0; i < defaultRuleRows.length; i++) {
        var row = defaultRuleRows[i];
        var label = 'условие ' + (i + 1);
        if (row.op === 'in' && !(row.right.kind === 'const' && row.right.constType.indexOf('list-') === 0)) {
            return { error: 'Для оператора «∈» справа нужен список значений (' + label + ')' };
        }
        var left = defaultOperandExpression(row.left, label);
        if (left.error) return left;
        var right = defaultOperandExpression(row.right, label);
        if (right.error) return right;
        parts.push({ op: row.op, args: [left.expression, right.expression] });
    }
    return { expression: parts.length === 1 ? parts[0] : { op: defaultRuleJoin, args: parts } };
}

document.getElementById('configAddDefaultRule').addEventListener('click', function () {
    if (!configState.template.length) { showMessage('Сначала выберите изделие с сохранённым шаблоном параметров', 'error'); return; }
    defaultRuleRows = [newDefaultRuleRow()];
    defaultRuleJoin = 'and';
    document.getElementById('configDefaultJoin').value = 'and';
    document.getElementById('configDefaultRuleName').value = '';
    document.getElementById('configDefaultRuleDescription').value = '';
    document.getElementById('configDefaultRuleForm').hidden = false;
    renderDefaultRuleRows();
});

document.getElementById('configDefaultJoin').addEventListener('change', function () { defaultRuleJoin = this.value; });

document.getElementById('configDefaultAddCondition').addEventListener('click', function () {
    if (document.getElementById('configDefaultRuleForm').hidden) return;
    defaultRuleRows.push(newDefaultRuleRow());
    renderDefaultRuleRows();
});

document.getElementById('configCancelDefaultRule').addEventListener('click', function () {
    document.getElementById('configDefaultRuleForm').hidden = true;
});

document.getElementById('configDefaultRuleForm').addEventListener('submit', function (e) {
    e.preventDefault();
    var name = document.getElementById('configDefaultRuleName').value.trim();
    var description = document.getElementById('configDefaultRuleDescription').value.trim();
    if (!name) { showMessage('Укажите название правила', 'error'); return; }
    var built = buildDefaultRuleExpression();
    if (built.error) { showMessage(built.error, 'error'); return; }
    apiRequest('/api/configuration/default-rules/', 'POST', { name: name, expression: built.expression, description: description }).then(function () {
        showMessage('Правило добавлено в библиотеку');
        document.getElementById('configDefaultRuleForm').hidden = true;
        defaultRuleRows = [];
        loadDefaultRules();
    }).catch(function (error) { showMessage(error.message, 'error'); });
});

// ---------- список типовых изделий ----------

function loadConfigTemplates() {
    return apiRequest('/api/configuration/templates/').then(function (templates) {
        renderConfigTemplates(templates);
        var select = document.getElementById('configProductSelect');
        // Ничего не выбрано — открываем первое типовое изделие, чтобы блоки проверки и правил были готовы к работе.
        if (select && !select.value && templates.length) {
            select.value = String(templates[0].product_id);
            loadConfigProduct(templates[0].product_id);
        }
    }).catch(function (error) { showMessage(error.message, 'error'); });
}

function renderConfigTemplates(templates) {
    document.getElementById('configTemplates').innerHTML = renderTable([
        { title: 'Изделие', render: function (t) { return escapeHtml(t.product_name) + (t.designation ? ' <span class="muted">' + escapeHtml(t.designation) + '</span>' : ''); } },
        { title: 'Параметров', render: function (t) { return escapeHtml(String(t.parameters_count)); } },
        { title: 'Правил', render: function (t) { return escapeHtml(String(t.rules_count)); } },
        { title: 'Вариантов', render: function (t) { return escapeHtml(String(t.variants_count)); } },
        { title: 'Действия', render: function (t) {
            return '<button type="button" data-edit-template="' + t.product_id + '">Изменить</button> ' +
                '<button type="button" class="danger" data-delete-template="' + t.product_id + '"' + (t.variants_count ? ' disabled title="По шаблону созданы варианты исполнения, удалить нельзя"' : '') + '>Удалить</button>';
        } }
    ], templates, 'Типовых изделий пока нет. Выберите изделие ниже, добавьте параметры и сохраните шаблон');
}

function initConfigTemplatesCollapse() {
    var toggle = document.getElementById('configTemplatesToggle');
    var body = document.getElementById('configTemplatesBody');
    if (!toggle || !body) return;
    toggle.setAttribute('aria-expanded', 'false');
    body.hidden = true;
    toggle.addEventListener('click', function () {
        var expanded = toggle.getAttribute('aria-expanded') === 'true';
        toggle.setAttribute('aria-expanded', expanded ? 'false' : 'true');
        body.hidden = expanded;
    });
}
initConfigTemplatesCollapse();

document.getElementById('configTemplates').addEventListener('click', function (e) {
    var editId = e.target.dataset.editTemplate, deleteId = e.target.dataset.deleteTemplate;
    if (editId) {
        var select = document.getElementById('configProductSelect');
        select.value = editId;
        loadConfigProduct(Number(editId));
        var settings = document.querySelector('.config-settings');
        if (settings) settings.open = true;
        select.scrollIntoView({ behavior: 'smooth', block: 'center' });
        return;
    }
    if (!deleteId) return;
    if (!confirm('Удалить шаблон параметров и все его правила? Это действие нельзя отменить.')) return;
    apiRequest('/api/configuration/' + deleteId + '/delete/', 'DELETE').then(function () {
        showMessage('Шаблон удалён');
        if (document.getElementById('configProductSelect').value === String(deleteId)) loadConfigProduct(Number(deleteId));
        return loadConfigTemplates();
    }).catch(function (error) { showMessage(error.message, 'error'); });
});

// ---------- окно параметра (добавление и изменение) ----------

var paramModalState = { index: null };

function paramEl(id) { return document.getElementById(id); }

function syncParamTypeFields() {
    var type = paramEl('paramType').value;
    paramEl('paramRangeFields').hidden = !(type === 'number' || type === 'integer');
    paramEl('paramChoicesField').hidden = type !== 'enum';
}

function showParamError(text) {
    var box = paramEl('paramFormError');
    box.textContent = text || '';
    box.hidden = !text;
}

function highlightParamFormError(text) {
    ['paramKey', 'paramLabel', 'paramMin', 'paramMax', 'paramChoices'].forEach(function (id) {
        clearFieldError(paramEl(id));
    });
    if (!text) return;
    if (/Ключ/i.test(text)) markFieldError(paramEl('paramKey'), text);
    else if (/название/i.test(text)) markFieldError(paramEl('paramLabel'), text);
    else if (/вариант/i.test(text)) markFieldError(paramEl('paramChoices'), text);
    else if (/числ|Границ|цел|Минимум|максимум/i.test(text)) {
        markFieldError(paramEl('paramMin'), text);
        markFieldError(paramEl('paramMax'), text);
    }
}

function openParamModal(index) {
    if (!paramEl('configProductSelect').value) { showMessage('Сначала выберите изделие', 'error'); return; }
    var editing = index !== undefined && index !== null;
    var p = editing ? configState.template[index] : { key: '', label: '', type: 'number' };
    paramModalState.index = editing ? index : null;
    paramEl('paramModalTitle').textContent = editing ? 'Изменить параметр' : 'Добавить параметр';
    paramEl('paramSubmit').textContent = editing ? 'Сохранить' : 'Добавить';
    paramEl('paramKey').value = p.key;
    paramEl('paramKey').readOnly = editing; // ключ используется в правилах, поэтому не меняется
    paramEl('paramLabel').value = p.label;
    paramEl('paramType').value = p.type;
    paramEl('paramMin').value = p.min !== undefined && p.min !== null ? p.min : '';
    paramEl('paramMax').value = p.max !== undefined && p.max !== null ? p.max : '';
    paramEl('paramChoices').value = (p.choices || []).join('\n');
    showParamError('');
    highlightParamFormError('');
    syncParamTypeFields();
    paramEl('overlay').hidden = false;
    paramEl('paramModal').hidden = false;
    (editing ? paramEl('paramLabel') : paramEl('paramKey')).focus();
}

function closeParamModal() {
    paramEl('paramModal').hidden = true;
    paramEl('overlay').hidden = true;
}

// Собирает параметр из формы; при ошибке возвращает строку с описанием
function readParamForm() {
    var key = paramEl('paramKey').value.trim();
    var label = paramEl('paramLabel').value.trim();
    var type = paramEl('paramType').value;
    if (!/^[A-Za-z_][A-Za-z0-9_]*$/.test(key)) return 'Ключ: только латинские буквы, цифры и _, первым символом не цифра';
    if (configState.template.some(function (q, j) { return q.key === key && j !== paramModalState.index; })) return 'Параметр с ключом «' + key + '» уже есть';
    if (!label) return 'Укажите название параметра';
    var p = { key: key, label: label, type: type };
    if (type === 'number' || type === 'integer') {
        var minText = paramEl('paramMin').value.trim(), maxText = paramEl('paramMax').value.trim();
        if (minText !== '') p.min = Number(minText);
        if (maxText !== '') p.max = Number(maxText);
        if ((p.min !== undefined && !isFinite(p.min)) || (p.max !== undefined && !isFinite(p.max))) return 'Границы должны быть числами';
        if (type === 'integer' && ((p.min !== undefined && !Number.isInteger(p.min)) || (p.max !== undefined && !Number.isInteger(p.max)))) return 'Для целого числа границы тоже должны быть целыми';
        if (p.min !== undefined && p.max !== undefined && p.min > p.max) return 'Минимум не может быть больше максимума';
    }
    if (type === 'enum') {
        var seen = {};
        p.choices = paramEl('paramChoices').value.split('\n').map(function (x) { return x.trim(); }).filter(function (x) {
            if (!x || seen[x]) return false;
            seen[x] = true;
            return true;
        });
        if (!p.choices.length) return 'Укажите хотя бы один вариант';
    }
    return p;
}

paramEl('configProductSelect').addEventListener('change', function () {
    if (configState.orderEdit && String(configState.orderEdit.productId) !== String(this.value)) {
        configState.orderEdit = null;
        renderOrderEditContext();
    }
    loadConfigProduct(this.value);
});
paramEl('configAddParameter').addEventListener('click', function () { openParamModal(); });
paramEl('paramType').addEventListener('change', syncParamTypeFields);
paramEl('paramCancel').addEventListener('click', closeParamModal);
paramEl('overlay').addEventListener('click', function () { if (!paramEl('paramModal').hidden) closeParamModal(); });
document.addEventListener('keydown', function (e) { if (e.key === 'Escape' && !paramEl('paramModal').hidden) closeParamModal(); });
paramEl('paramForm').addEventListener('submit', function (e) {
    e.preventDefault();
    var result = readParamForm();
    if (typeof result === 'string') { showParamError(result); highlightParamFormError(result); return; }
    var editing = paramModalState.index !== null;
    if (editing) {
        if (configState.template[paramModalState.index].type !== result.type) delete configState.values[result.key];
        configState.template[paramModalState.index] = result;
    } else {
        configState.template.push(result);
    }
    closeParamModal();
    renderConfigParameters(configState.values);
    renderConfigRuleConditions();
    saveTemplateParameters(editing ? 'Параметр изменён и сохранён' : 'Параметр добавлен и сохранён');
});

paramEl('configParameters').addEventListener('click', function (e) {
    if (e.target.matches('[data-edit-param]')) { openParamModal(Number(e.target.dataset.editParam)); return; }
    if (!e.target.matches('[data-remove-param]')) return;
    configState.template.splice(Number(e.target.dataset.removeParam), 1); renderConfigParameters(configState.values);
    renderConfigRuleConditions();
    saveTemplateParameters('Параметр удалён');
});

// Параметры шаблона сохраняются сразу, чтобы после обновления страницы они не возвращались.
function saveTemplateParameters(message) {
    var productId = Number(document.getElementById('configProductSelect').value);
    if (!productId) return;
    apiRequest('/api/configuration/template/', 'POST', {
        product_id: productId,
        parameters: configState.template
    }).then(function () {
        configState.hasTemplate = true;
        if (Number(document.getElementById('configProductSelect').value) === productId) {
            showMessage(message || 'Параметры шаблона сохранены');
        }
        loadConfigTemplates();
    }).catch(function (error) {
        showMessage(error.message, 'error');
        loadConfigProduct(productId);
    });
}

// ---------- шаблон, правила, проверка, варианты ----------

function saveConfigurationTemplate(message, withParameters) {
    var productId = Number(document.getElementById('configProductSelect').value);
    if (!productId) { showMessage('Выберите изделие', 'error'); return; }
    // У нового изделия шаблона ещё нет — «Сохранить слоты» создаёт его вместе с параметрами.
    if (!withParameters && !configState.hasTemplate) {
        withParameters = true;
        message = message || 'Шаблон и слоты сохранены';
    }
    // После сохранения изделие становится типовым сразу, без повторного выбора.
    var slots = configState.slots.map(function (slot) {
        return { key: slot.key, label: slot.label, classifier_node_id: slot.classifier_node_id,
            is_required: !!slot.is_required, quantity: slot.quantity != null ? slot.quantity : 1 };
    });
    var payload = { product_id: productId, slots: slots };
    if (withParameters) payload.parameters = configState.template;
    apiRequest('/api/configuration/template/', 'POST', payload).then(function (data) {
        configState.slots = data.slots || [];
        renderConfigSlots();
        if (withParameters && Number(document.getElementById('configProductSelect').value) === productId) {
            configState.hasTemplate = true;
        }
        showMessage(message || 'Шаблон и слоты сохранены');
        loadConfigTemplates();
        if (withParameters) return loadConfigProduct(productId);
        // Сохранены только слоты: параметры, правила и введённые значения не трогаем
        return loadSlotCandidates().then(function () {
            renderConfigComponents();
            runConfigCheck();
        });
    }).catch(function (error) { showMessage(error.message, 'error'); });
}

document.getElementById('configSaveParameters').addEventListener('click', function () {
    saveTemplateParameters('Параметры сохранены');
});

document.getElementById('configSaveSlots').addEventListener('click', function () {
    saveConfigurationTemplate('Слоты сохранены', false);
});

document.querySelectorAll('input[name="configRuleMode"]').forEach(function (radio) {
    radio.addEventListener('change', function () {
        if (!this.checked || this.value === configRuleMode) return;
        if (this.value === 'complex') {
            if (!configComplexDraftInitialized) {
                var simple = buildConfigRuleExpression(configRuleTree);
                configComplexTree = simple.expression ? expressionToComplexNode(simple.expression) : configComplexRoot(false);
                configComplexDraftInitialized = true;
            }
            setConfigRuleMode('complex');
        } else {
            var complex = buildComplexExpression(false);
            var simpleTree = complex.expression && expressionToConfigRuleNode(complex.expression);
            if (simpleTree) {
                configRuleTree = simpleTree.type === 'condition' ? { type: 'group', op: 'and', children: [simpleTree] } : simpleTree;
                renderConfigRuleConditions();
            }
            setConfigRuleMode('simple');
        }
    });
});

bindComplexEditor(document.getElementById('configComplexEditor'), false);
bindComplexEditor(document.getElementById('configFunctionExpression'), true);

document.getElementById('configRuleForm').addEventListener('submit', function (e) {
    e.preventDefault();
    var productId = Number(document.getElementById('configProductSelect').value);
    if (!productId) { showMessage('Сначала выберите изделие', 'error'); return; }
    if (!configState.template.length) { showMessage('Сначала добавьте и сохраните параметры изделия', 'error'); return; }
    var name = document.getElementById('configRuleName').value.trim();
    if (!name) { showMessage('Укажите название правила', 'error'); return; }
    if (configState.rules.some(function (rule) {
        return rule.id !== configRuleEditingId && rule.name.trim().toLocaleLowerCase('ru-RU') === name.toLocaleLowerCase('ru-RU');
    })) {
        showMessage('Правило с таким названием уже существует для этого изделия', 'error');
        return;
    }
    var result;
    if (configRuleMode === 'complex') {
        result = buildComplexExpression(false);
        if (!result.error && result.resultType !== 'boolean') result.error = 'Сложное правило должно возвращать логическое значение';
    } else {
        result = buildConfigRuleExpression(configRuleTree);
    }
    if (result.error) { showMessage(result.error, 'error'); return; }
    var expression = result.expression;
    var method = configRuleEditingId ? 'PUT' : 'POST';
    var url = configRuleEditingId ? '/api/configuration/rules/' + configRuleEditingId + '/' : '/api/configuration/rules/';
    var description = document.getElementById('configRuleDescription').value.trim();
    apiRequest(url, method, { product_id: productId, name: name, expression: expression, description: description }).then(function (rule) {
        if (configRuleEditingId) {
            configState.rules = configState.rules.map(function (item) { return item.id === rule.id ? rule : item; });
            showMessage('Правило изменено');
        } else {
            configState.rules.push(rule);
            showMessage('Правило добавлено');
        }
        renderConfigRules();
        setConfigRuleEditMode(null);
        loadConfigTemplates();
    }).catch(function (error) { showMessage(error.message, 'error'); });
});

document.getElementById('configAddFunction').addEventListener('click', function () {
    openConfigFunctionEditor(null);
});

document.getElementById('configAddFunctionArgument').addEventListener('click', function () {
    configFunctionArguments.push({ key: '', label: '', type: 'number' });
    renderConfigFunctionArguments();
    renderConfigComplexEditors();
});

document.getElementById('configFunctionArguments').addEventListener('input', function (event) {
    var target = event.target;
    var index = Number(target.dataset.functionArgKey !== undefined ? target.dataset.functionArgKey : target.dataset.functionArgLabel);
    if (!Number.isInteger(index) || !configFunctionArguments[index]) return;
    if (target.dataset.functionArgKey !== undefined) configFunctionArguments[index].key = target.value.trim();
    if (target.dataset.functionArgLabel !== undefined) configFunctionArguments[index].label = target.value;
});

document.getElementById('configFunctionArguments').addEventListener('change', function (event) {
    var target = event.target;
    if (target.dataset.functionArgKey !== undefined) {
        configFunctionArguments[Number(target.dataset.functionArgKey)].key = target.value.trim();
        renderConfigComplexEditors();
    }
    if (target.dataset.functionArgLabel !== undefined) {
        configFunctionArguments[Number(target.dataset.functionArgLabel)].label = target.value.trim();
        renderConfigComplexEditors();
    }
    if (target.dataset.functionArgType !== undefined) {
        configFunctionArguments[Number(target.dataset.functionArgType)].type = target.value;
        renderConfigComplexEditors();
    }
});

document.getElementById('configFunctionArguments').addEventListener('click', function (event) {
    var button = event.target.closest('[data-remove-function-arg]');
    if (!button) return;
    configFunctionArguments.splice(Number(button.dataset.removeFunctionArg), 1);
    renderConfigFunctionArguments();
    renderConfigComplexEditors();
});

document.getElementById('configCancelFunction').addEventListener('click', closeConfigFunctionEditor);

document.getElementById('configFunctionForm').addEventListener('submit', function (event) {
    event.preventDefault();
    var name = document.getElementById('configFunctionName').value.trim();
    var returnType = document.getElementById('configFunctionReturnType').value;
    var keys = new Set();
    if (!name) { showMessage('Укажите название функции', 'error'); return; }
    for (var i = 0; i < configFunctionArguments.length; i++) {
        var argument = configFunctionArguments[i];
        if (!/^[A-Za-z_][A-Za-z0-9_]*$/.test(argument.key) || keys.has(argument.key)) {
            showMessage('Ключи аргументов должны быть уникальны и состоять из латиницы, цифр и _', 'error');
            return;
        }
        if (!argument.label.trim()) { showMessage('Укажите название каждого аргумента', 'error'); return; }
        keys.add(argument.key);
    }
    var expression = buildComplexExpression(true);
    if (expression.error) { showMessage(expression.error, 'error'); return; }
    if (expression.resultType !== returnType) {
        showMessage('Выражение возвращает другой тип. Исправьте тип результата или выражение.', 'error');
        return;
    }
    var method = configFunctionEditingId ? 'PUT' : 'POST';
    var url = configFunctionEditingId ? '/api/configuration/functions/' + configFunctionEditingId + '/' : '/api/configuration/functions/';
    apiRequest(url, method, {
        name: name,
        arguments: configFunctionArguments,
        return_type: returnType,
        expression: expression.expression
    }).then(function () {
        showMessage(configFunctionEditingId ? 'Функция изменена' : 'Функция создана');
        closeConfigFunctionEditor();
        return loadConfigurationFunctions().then(function () {
            var productId = Number(document.getElementById('configProductSelect').value);
            return productId ? loadConfigProduct(productId) : null;
        });
    }).catch(function (error) { showMessage(error.message, 'error'); });
});

document.getElementById('configFunctions').addEventListener('click', function (event) {
    var edit = event.target.closest('[data-edit-function]');
    if (edit) {
        var functionToEdit = configState.functions.find(function (fn) { return fn.id === Number(edit.dataset.editFunction); });
        if (functionToEdit) openConfigFunctionEditor(functionToEdit);
        return;
    }
    var remove = event.target.closest('[data-delete-function]');
    if (!remove) return;
    var functionToDelete = configState.functions.find(function (fn) { return fn.id === Number(remove.dataset.deleteFunction); });
    if (!functionToDelete || !confirm('Удалить функцию «' + functionToDelete.name + '»?')) return;
    apiRequest('/api/configuration/functions/' + functionToDelete.id + '/', 'DELETE').then(function () {
        showMessage('Функция удалена');
        return loadConfigurationFunctions().then(function () {
            var productId = Number(document.getElementById('configProductSelect').value);
            return productId ? loadConfigProduct(productId) : null;
        });
    }).catch(function (error) { showMessage(error.message, 'error'); });
});

document.getElementById('configRuleConditions').addEventListener('change', function (e) {
    var target = e.target;
    if (target.dataset.ruleGroupOp !== undefined) {
        getConfigRuleNode(target.dataset.ruleGroupOp).op = target.value;
        return;
    }
    if (target.dataset.ruleParam !== undefined) {
        var parameterCondition = getConfigRuleNode(target.dataset.ruleParam);
        parameterCondition.param = target.value;
        parameterCondition.value = '';
        renderConfigRuleConditions();
        return;
    }
    if (target.dataset.ruleOperator !== undefined) {
        var operatorCondition = getConfigRuleNode(target.dataset.ruleOperator);
        operatorCondition.operator = target.value;
        operatorCondition.value = '';
        renderConfigRuleConditions();
        return;
    }
    if (target.dataset.ruleValue !== undefined) getConfigRuleNode(target.dataset.ruleValue).value = target.value;
});

document.getElementById('configRuleConditions').addEventListener('input', function (e) {
    if (e.target.dataset.ruleValue !== undefined) getConfigRuleNode(e.target.dataset.ruleValue).value = e.target.value;
});

document.getElementById('configRuleConditions').addEventListener('click', function (e) {
    var addCondition = e.target.closest('[data-add-rule-condition]');
    if (addCondition) {
        getConfigRuleNode(addCondition.dataset.addRuleCondition).children.push(newConfigRuleCondition());
        renderConfigRuleConditions();
        return;
    }
    var addGroup = e.target.closest('[data-add-rule-group]');
    if (addGroup) {
        getConfigRuleNode(addGroup.dataset.addRuleGroup).children.push(newConfigRuleGroup());
        renderConfigRuleConditions();
        return;
    }
    var remove = e.target.closest('[data-remove-rule-node]');
    if (!remove) return;
    var path = remove.dataset.removeRuleNode.split('.');
    var index = Number(path.pop());
    var parent = path.length ? getConfigRuleNode(path.join('.')) : configRuleTree;
    if (parent.children.length <= 1) return;
    parent.children.splice(index, 1);
    renderConfigRuleConditions();
});

document.getElementById('configRuleCancelEdit').addEventListener('click', function () {
    setConfigRuleEditMode(null);
});

document.getElementById('configRules').addEventListener('click', function (e) {
    var editButton = e.target.closest('[data-edit-rule]');
    if (editButton) {
        var rule = configState.rules.find(function (item) { return item.id === Number(editButton.dataset.editRule); });
        if (rule) setConfigRuleEditMode(rule);
        return;
    }
    var deleteButton = e.target.closest('[data-delete-rule]');
    if (!deleteButton) return;
    var ruleId = Number(deleteButton.dataset.deleteRule);
    var ruleToDelete = configState.rules.find(function (item) { return item.id === ruleId; });
    if (!ruleToDelete || !confirm('Удалить правило «' + ruleToDelete.name + '»? Это действие нельзя отменить.')) return;
    apiRequest('/api/configuration/rules/' + ruleId + '/', 'DELETE').then(function () {
        configState.rules = configState.rules.filter(function (item) { return item.id !== ruleId; });
        if (configRuleEditingId === ruleId) setConfigRuleEditMode(null);
        renderConfigRules();
        showMessage('Правило удалено');
        loadConfigTemplates();
    }).catch(function (error) { showMessage(error.message, 'error'); });
});
// Подтвердить конфигурацию: сохранить вариант и (если конфигуратор открыт из заказа)
// применить его к позиции заказа и вернуться на страницу заказа
function assignOrderEditVariant(variantId) {
    var ctx = configState.orderEdit;
    if (!ctx) {
        showMessage('Конфигурация подтверждена: вариант исполнения №' + variantId);
        return Promise.resolve();
    }
    var request;
    if (ctx.lineId) {
        request = apiRequest('/api/orders/lines/' + ctx.lineId + '/', 'PUT', { variant_id: variantId });
    } else {
        request = apiRequest('/api/orders/' + ctx.orderId + '/lines/', 'POST', {
            product_id: ctx.productId, variant_id: variantId, quantity: ctx.quantity
        });
    }
    return request.then(function () {
        var orderId = ctx.orderId;
        configState.orderId = orderId;
        configState.orderEdit = null;
        renderOrderEditContext();
        goToTab('orders');
        window.scrollTo({ top: 0, behavior: 'smooth' });
        showMessage('Конфигурация подтверждена и сохранена в заказе');
    });
}

document.getElementById('configConfirmVariant').addEventListener('click', function () {
    var productId = Number(document.getElementById('configProductSelect').value);
    if (!productId) { showMessage('Выберите изделие', 'error'); return; }
    var ctx = configState.orderEdit;
    var existingSelect = document.getElementById('configExistingVariantSelect');
    var existingVariantId = ctx && existingSelect && existingSelect.value ? Number(existingSelect.value) : null;
    if (existingVariantId) {
        assignOrderEditVariant(existingVariantId).catch(function (error) { showMessage(error.message, 'error'); });
        return;
    }
    if (!configState.hasTemplate) {
        showMessage('Для изделия не настроен шаблон конфигурации', 'error');
        return;
    }
    var parameters = collectConfigValues();
    var components = collectConfigComponents();
    apiRequest('/api/configuration/check/', 'POST', {
        product_id: productId, parameters: parameters, components: components
    }).then(function (report) {
        configState.checkReport = report;
        renderConfigCheckReport(report);
        if (!report.valid) {
            throw new Error('Конфигурация не прошла проверку: нарушений — ' + report.issues.length);
        }
        return apiRequest('/api/configuration/variants/', 'POST', {
            product_id: productId, parameters: parameters, components: components
        });
    }).then(function (variant) {
        configState.variantId = variant.id;
        showMessage('Вариант исполнения №' + variant.id + ' создан');
        return Promise.all([loadConfigVariants(productId), loadConfigTemplates()]).then(function () {
            return assignOrderEditVariant(variant.id);
        });
    }).catch(function (error) { showMessage(error.message, 'error'); });
});

// ---------- заказы ----------

function isValidOrderContact(value) {
    var contact = value.trim();
    if (!contact) return false;
    if (/^[^\s@]+@[^\s@]+\.[^\s@]+$/.test(contact)) return true;
    var digits = contact.replace(/\D/g, '');
    return /^[\d\s()+-]+$/.test(contact) && digits.length >= 10 && digits.length <= 15;
}

// Переход из карточки товара во вкладку «Заказы» с выбором этого товара в списке
function openOrderForProduct(productId) {
    configState.pendingOrderProductId = Number(productId) || null;
    if (location.hash === '#orders') {
        showTab('orders');
    } else {
        location.hash = 'orders';
    }
}

function orderOwnerName() {
    return (document.body.getAttribute('data-user-name') || '').trim();
}

// Обычному пользователю имя контактного лица подставляется из профиля, но остаётся редактируемым
function prefillOrderContact(force) {
    if (isSuperuser()) return;
    var input = document.getElementById('orderContact');
    var name = orderOwnerName();
    if (!input || !name) return;
    if (force || !input.value.trim()) input.value = name;
}

document.getElementById('orderForm').addEventListener('submit', function (e) {
    e.preventDefault();
    var organization = document.getElementById('orderOrganization');
    var contactPerson = document.getElementById('orderContact');
    var contactInfo = document.getElementById('orderContactInfo');
    var dueDate = document.getElementById('orderDueDate');
    if (!organization.value.trim()) { organization.setCustomValidity('Укажите организацию'); organization.reportValidity(); return; }
    organization.setCustomValidity('');
    if (!contactPerson.value.trim()) { contactPerson.setCustomValidity('Укажите контактное лицо'); contactPerson.reportValidity(); return; }
    contactPerson.setCustomValidity('');
    if (!isValidOrderContact(contactInfo.value)) {
        contactInfo.setCustomValidity('Укажите корректный e-mail или телефон из 10–15 цифр');
        contactInfo.reportValidity();
        return;
    }
    contactInfo.setCustomValidity('');
    setOrderDueDateDefaults();
    if (!dueDate.value) { dueDate.setCustomValidity('Укажите срок изготовления'); dueDate.reportValidity(); return; }
    if (dueDate.value < dueDate.min) { dueDate.setCustomValidity('Срок изготовления не может быть раньше сегодняшней даты'); dueDate.reportValidity(); return; }
    dueDate.setCustomValidity('');
    apiRequest('/api/orders/create/', 'POST', { organization: organization.value, contact: contactPerson.value, contact_info: contactInfo.value, due_date: dueDate.value }).then(function (order) {
        configState.orderId = order.id;
        e.target.reset();
        prefillOrderContact(true);
        setOrderDueDateDefaults();
        loadNextOrderNumber();
        loadOrders();
    }).catch(function (error) { showMessage(error.message, 'error'); });
});

document.getElementById('orderContactInfo').addEventListener('input', function () {
    this.setCustomValidity(isValidOrderContact(this.value) ? '' : 'Укажите корректный e-mail или телефон из 10–15 цифр');
});
['orderOrganization', 'orderContact'].forEach(function (id) {
    document.getElementById(id).addEventListener('input', function () { this.setCustomValidity(this.value.trim() ? '' : 'Заполните обязательное поле'); });
});
var orderDueDateInput = document.getElementById('orderDueDate');
orderDueDateInput.addEventListener('change', function () {
    this.setCustomValidity(this.value && this.value >= this.min ? '' : 'Срок изготовления не может быть раньше сегодняшней даты');
});
function loadOrders() { return apiRequest('/api/orders/').then(renderOrders); }
function renderOrders(orders) {
    configState.orders = orders;
    var select = document.getElementById('orderSelect');
    select.innerHTML = '<option value="">— Выберите заказ —</option>' + orders.map(function (o) { return '<option value="' + o.id + '" ' + (o.id === configState.orderId ? 'selected' : '') + '>' + escapeHtml(o.number) + ' — ' + escapeHtml(o.organization) + '</option>'; }).join('');
    document.getElementById('ordersList').innerHTML = renderTable([
        { title: 'Заказ', render: function (o) { return escapeHtml(o.number); } },
        { title: 'Организация', render: function (o) { return escapeHtml(o.organization || '—'); } },
        { title: 'Срок', render: function (o) { return escapeHtml(o.due_date || '—'); } },
        { title: 'Статус', render: function (o) {
            return '<span class="order-status-badge ' + (o.status === 'in_progress' ? 'status-in-progress' : 'status-new') + '">'
                + orderStatusLabel(o.status) + '</span>';
        } },
        { title: 'Действия', render: function (o) {
            var locked = orderIsLocked(o);
            return '<button type="button" data-open-order="' + o.id + '">Состав</button> '
                + '<button type="button" class="danger" data-delete-order="' + o.id + '"'
                + (locked ? ' disabled title="Заказ в процессе — изменения доступны только суперпользователю"'
                          : ' title="Удалить заказ вместе с его позициями"') + '>Удалить</button>';
        } }
    ], orders, 'Заказов пока нет');
}
document.getElementById('orderSelect').addEventListener('change', function () { configState.orderId = Number(this.value) || null; loadOrderDetail(); });
document.getElementById('ordersList').addEventListener('click', function (e) {
    if (e.target.dataset.openOrder) { configState.orderId = Number(e.target.dataset.openOrder); loadOrderDetail(); return; }
    if (!e.target.dataset.deleteOrder) return;
    var orderId = Number(e.target.dataset.deleteOrder);
    var order = configState.orders.find(function (item) { return item.id === orderId; });
    if (!order || !confirm('Удалить заказ «' + order.number + '» вместе со всеми позициями? Варианты исполнения останутся.')) return;
    apiRequest('/api/orders/' + orderId + '/', 'DELETE').then(function () {
        if (configState.orderId === orderId) {
            configState.orderId = null;
            document.getElementById('orderLines').innerHTML = '';
        }
        showMessage('Заказ удалён');
        loadOrders();
        loadNextOrderNumber();
    }).catch(function (error) { showMessage(error.message, 'error'); });
});
function loadOrderDetail() {
    var orderId = configState.orderId;
    if (!orderId) {
        configState.currentOrder = null;
        document.getElementById('orderLines').innerHTML = '';
        updateOrderControlsLocked(null);
        return;
    }
    document.getElementById('orderSelect').value = orderId;
    return apiRequest('/api/orders/' + orderId + '/').then(function (order) {
        if (configState.orderId !== orderId) return;
        configState.currentOrder = order;
        var locked = orderIsLocked(order);
        updateOrderControlsLocked(order);
        var lockTitle = ' title="Заказ в процессе — изменения доступны только суперпользователю"';
        var variantLabels = { fat: 'Массовая доля жира, %', state: 'Состояние', weight: 'Масса куска, кг' };
        var linesHtml = renderTable([
            { title: 'Изделие', render: function (r) { return escapeHtml(r.product_name); } },
            { title: 'Вариант исполнения', render: function (r) {
                var label = '<span class="muted">Без варианта</span>';
                if (r.variant_id) {
                    var parameters = Object.entries(r.parameters || {}).map(function (entry) {
                        return '<span class="order-param"><strong>' + escapeHtml(variantLabels[entry[0]] || entry[0]) + ':</strong> ' + escapeHtml(String(entry[1])) + '</span>';
                    }).join('');
                    label = '<strong>№ ' + escapeHtml(String(r.variant_id)) + '</strong>' + (parameters ? '<div class="order-variant-params">' + parameters + '</div>' : '');
                }
                return '<div class="order-variant-cell"><div class="order-variant-label">' + label + '</div>'
                    + '<button type="button" class="small order-line-edit" data-edit-line-variant="' + r.id + '"'
                    + ' data-product-id="' + r.product_id + '" data-variant-id="' + (r.variant_id || '') + '"'
                    + (locked ? ' disabled' + lockTitle : ' title="Изменить вариант исполнения"') + '>Изменить</button></div>';
            } },
            { title: 'Количество', render: function (r) {
                return '<div class="order-line-actions"><input type="number" min="1" step="1" value="' + r.quantity + '" data-quantity="' + r.id + '" aria-label="Количество"' + (locked ? ' disabled' : '') + '><button type="button" class="danger" data-delete-line="' + r.id + '" title="Удалить позицию заказа"' + (locked ? ' disabled' + lockTitle : '') + '>Удалить</button></div>';
            } }
        ], order.lines, 'Позиции заказа не добавлены', 'order-lines-table');
        var statusBadge = '<span class="order-status-badge ' + (order.status === 'in_progress' ? 'status-in-progress' : 'status-new') + '">'
            + orderStatusLabel(order.status) + '</span>';
        var confirmBtn = order.status !== 'in_progress'
            ? '<button type="button" class="primary" data-confirm-order="' + order.id + '" title="Подтвердить заказ и перевести его в процесс">Подтвердить заказ</button>'
            : '';
        var deleteOrderBtn = '<button type="button" class="danger" data-delete-order="' + order.id + '" title="Удалить заказ вместе с его позициями"' + (locked ? ' disabled' : '') + '>Удалить заказ</button>';
        document.getElementById('orderLines').innerHTML = '<div class="order-document"><div class="order-document-header"><h4>Заказ ' + escapeHtml(order.number)
            + statusBadge + '</h4><div class="order-document-actions">' + confirmBtn
            + '<button type="button" data-print-order>Печатная форма</button>' + deleteOrderBtn
            + '</div></div><h5>Состав заказа</h5>' + linesHtml + '</div>';
    }).catch(function (error) { showMessage(error.message, 'error'); });
}
document.getElementById('orderProductSelect').addEventListener('change', function () {
    loadOrderVariants(Number(this.value)).catch(function (error) { showMessage(error.message, 'error'); });
});

document.getElementById('orderAddLine').addEventListener('click', function () {
    var productId = Number(document.getElementById('orderProductSelect').value);
    var variantValue = document.getElementById('orderVariantSelect').value;
    var selectedVariantId = variantValue ? Number(variantValue) : null;
    if (!configState.orderId || !productId) { showMessage('Выберите заказ и изделие', 'error'); return; }
    if (orderIsLocked(configState.currentOrder)) {
        showMessage('Заказ в процессе — изменения доступны только суперпользователю', 'error');
        return;
    }
    if (!configState.orderVariantsReady) { showMessage('Дождитесь загрузки вариантов исполнения', 'error'); return; }
    var orderId = configState.orderId;
    var quantity = Number(document.getElementById('orderQuantity').value);
    if (!Number.isSafeInteger(quantity) || quantity < 1) { showMessage('Укажите целое количество больше нуля', 'error'); return; }
    var addButton = document.getElementById('orderAddLine');
    var productSelect = document.getElementById('orderProductSelect');
    addButton.disabled = true;
    productSelect.disabled = true;
    function restoreAddControls() {
        productSelect.disabled = orderIsLocked(configState.currentOrder);
        addButton.disabled = orderIsLocked(configState.currentOrder) || !configState.orderVariantsReady;
    }
    if (selectedVariantId) {
        apiRequest('/api/orders/' + orderId + '/lines/', 'POST', {
            product_id: productId, quantity: quantity, variant_id: selectedVariantId
        }).then(loadOrderDetail).then(loadConfigTemplates).then(function () {
            showMessage('Позиция добавлена в заказ');
        }).catch(function (error) {
            showMessage(error.message, 'error');
        }).then(restoreAddControls);
        return;
    }
    apiRequest('/api/configuration/' + productId + '/').then(function (data) {
        if (data.has_template) {
            // Нет выбранного существующего варианта — создаём новую конфигурацию в конфигураторе
            openConfiguratorForNewOrderLine(orderId, productId, quantity);
            restoreAddControls();
            return null;
        }
        return apiRequest('/api/orders/' + orderId + '/lines/', 'POST', {
            product_id: productId, quantity: quantity, variant_id: null
        }).then(loadOrderDetail).then(loadConfigTemplates).then(function () {
            showMessage('Позиция добавлена в заказ');
        });
    }).catch(function (error) {
        showMessage(error.message, 'error');
    }).then(function () {
        restoreAddControls();
    });
});
function printOrder(order) {
    var documentBox = document.getElementById('orderPrintDocument');
    var heading = '<h1>Заказ № ' + escapeHtml(order.number) + '</h1>';
    var fields = [['Организация', order.organization], ['Контактное лицо', order.contact], ['Телефон или e-mail', order.contact_info], ['Срок изготовления', order.due_date]];
    documentBox.innerHTML = heading + fields.map(function (field) {
        return '<p><strong>' + field[0] + ':</strong> ' + escapeHtml(field[1] || '—') + '</p>';
    }).join('') + renderTable([
        { title: 'Изделие', render: function (line) { return escapeHtml(line.product_name); } },
        { title: 'Вариант исполнения', render: function (line) {
            if (!line.variant_id) return 'Без варианта';
            var parameters = Object.entries(line.parameters || {}).map(function (entry) {
                return escapeHtml(entry[0]) + ': ' + escapeHtml(entry[1]);
            }).join('; ');
            return '№ ' + escapeHtml(line.variant_id) + (parameters ? ' — ' + parameters : '');
        } },
        { title: 'Количество', render: function (line) { return escapeHtml(line.quantity); } }
    ], order.lines, 'Позиции заказа не добавлены');
    document.body.classList.add('printing-order');
    try { window.print(); } finally { document.body.classList.remove('printing-order'); }
}

document.getElementById('orderLines').addEventListener('click', function (e) {
    var confirmBtn = e.target.closest('[data-confirm-order]');
    if (confirmBtn) {
        if (confirmBtn.disabled) return;
        var confirmOrderId = Number(confirmBtn.dataset.confirmOrder);
        if (!confirm('Подтвердить заказ? После подтверждения изменения будут недоступны для обычных пользователей.')) return;
        confirmBtn.disabled = true;
        apiRequest('/api/orders/' + confirmOrderId + '/confirm/', 'POST', {}).then(function (order) {
            showMessage('Заказ подтверждён и переведён в процесс');
            configState.currentOrder = order;
            if (configState.orderId === confirmOrderId) loadOrderDetail();
            return loadOrders();
        }).catch(function (error) {
            confirmBtn.disabled = false;
            showMessage(error.message, 'error');
        });
        return;
    }
    var editVariantBtn = e.target.closest('[data-edit-line-variant]');
    if (editVariantBtn) {
        if (editVariantBtn.disabled) return;
        openConfiguratorForOrderLine(
            configState.orderId,
            Number(editVariantBtn.dataset.editLineVariant),
            Number(editVariantBtn.dataset.productId),
            editVariantBtn.dataset.variantId ? Number(editVariantBtn.dataset.variantId) : null
        );
        return;
    }
    if (e.target.matches('[data-print-order]')) {
        apiRequest('/api/orders/' + configState.orderId + '/').then(printOrder).catch(function (error) { showMessage(error.message, 'error'); });
        return;
    }
    if (e.target.dataset.deleteOrder) {
        var orderId = Number(e.target.dataset.deleteOrder);
        var order = configState.orders.find(function (item) { return item.id === orderId; });
        if (!order || !confirm('Удалить заказ «' + order.number + '» вместе со всеми позициями? Варианты исполнения останутся.')) return;
        apiRequest('/api/orders/' + orderId + '/', 'DELETE').then(function () {
            configState.orderId = null;
            configState.currentOrder = null;
            document.getElementById('orderLines').innerHTML = '';
            updateOrderControlsLocked(null);
            showMessage('Заказ удалён');
            loadOrders();
            loadNextOrderNumber();
        }).catch(function (error) { showMessage(error.message, 'error'); });
        return;
    }
    var id = e.target.dataset.deleteLine;
    if (!id) return;
    if (!confirm('Удалить позицию заказа?')) return;
    apiRequest('/api/orders/lines/' + id + '/', 'DELETE')
        .then(loadOrderDetail)
        .catch(function (error) { showMessage(error.message, 'error'); });
});

document.getElementById('orderLines').addEventListener('change', function (e) {
    if (!e.target.matches('[data-quantity]')) return;
    if (orderIsLocked(configState.currentOrder)) {
        showMessage('Заказ в процессе — изменения доступны только суперпользователю', 'error');
        loadOrderDetail();
        return;
    }
    var quantity = Number(e.target.value);
    var lineId = Number(e.target.dataset.quantity);
    if (!Number.isSafeInteger(quantity) || quantity < 1) {
        showMessage('Количество должно быть положительным целым числом', 'error');
        loadOrderDetail();
        return;
    }
    apiRequest('/api/orders/lines/' + lineId + '/', 'PUT', { quantity: quantity })
        .then(loadOrderDetail)
        .then(function () { showMessage('Количество позиции обновлено'); })
        .catch(function (error) { showMessage(error.message, 'error'); });
});