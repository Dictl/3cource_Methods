var configState = { products: [], template: [], rules: [], hasTemplate: false, orderId: null, variantId: null, values: {} };

tabLoaders.configurator = function () {
    Promise.all([apiRequest('/api/products/'), apiRequest('/api/orders/')]).then(function (results) {
        configState.products = results[0];
        fillConfigProductSelects();
        renderOrders(results[1]);
    }).catch(function (error) { showMessage(error.message, 'error'); });
};

function fillConfigProductSelects() {
    ['configProductSelect', 'orderProductSelect'].forEach(function (id) {
        var select = document.getElementById(id);
        select.innerHTML = '<option value="">— Выберите изделие —</option>';
        configState.products.forEach(function (product) {
            select.insertAdjacentHTML('beforeend', '<option value="' + product.id + '">' + escapeHtml(product.name) + '</option>');
        });
    });
}

function renderConfigParameters(values) {
    var box = document.getElementById('configParameters');
    box.innerHTML = configState.template.map(function (p, i) {
        var val = values && values[p.key] !== undefined ? values[p.key] : '';
        var input;
        if (p.type === 'enum') {
            input = '<select data-param="' + escapeHtml(p.key) + '"><option value="">— Выберите —</option>' + (p.choices || []).map(function (choice) { return '<option value="' + escapeHtml(choice) + '" ' + (String(val) === String(choice) ? 'selected' : '') + '>' + escapeHtml(choice) + '</option>'; }).join('') + '</select>';
        } else if (p.type === 'boolean') {
            input = '<select data-param="' + escapeHtml(p.key) + '"><option value="">— Выберите —</option><option value="true" ' + (val === true ? 'selected' : '') + '>Да</option><option value="false" ' + (val === false ? 'selected' : '') + '>Нет</option></select>';
        } else {
            input = '<input data-param="' + escapeHtml(p.key) + '" type="' + (p.type === 'number' || p.type === 'integer' ? 'number' : 'text') + '" ' + (p.min !== undefined ? 'min="' + escapeHtml(p.min) + '"' : '') + ' ' + (p.max !== undefined ? 'max="' + escapeHtml(p.max) + '"' : '') + ' value="' + escapeHtml(val) + '">';
        }
        return '<label class="form-row">' + escapeHtml(p.label) + input + '<button type="button" data-remove-param="' + i + '">Удалить</button></label>';
    }).join('');
    box.querySelectorAll('[data-param]').forEach(function (input) { input.addEventListener('change', function () { configState.values[input.dataset.param] = parseConfigValue(input); }); });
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
    document.getElementById('configRules').innerHTML = configState.rules.length ? '<ul>' + configState.rules.map(function (r) { return '<li>' + escapeHtml(r.name) + ': <code>' + escapeHtml(JSON.stringify(r.expression)) + '</code></li>'; }).join('') + '</ul>' : '<p class="muted">Ограничения не заданы</p>';
}

function loadConfigProduct(productId) {
    configState.variantId = null;
    if (!productId) { configState.template = []; configState.rules = []; configState.hasTemplate = false; renderConfigParameters(); renderConfigRules(); return; }
    return apiRequest('/api/configuration/' + productId + '/').then(function (data) {
        if (document.getElementById('configProductSelect').value !== String(productId)) return;
        configState.template = data.template || [];
        configState.hasTemplate = data.has_template;
        configState.rules = data.rules;
        configState.values = {};
        renderConfigParameters(); renderConfigRules();
    }).catch(function (error) { showMessage(error.message, 'error'); });
}

document.getElementById('configProductSelect').addEventListener('change', function () { loadConfigProduct(this.value); });
document.getElementById('configAddParameter').addEventListener('click', function () {
    var key = prompt('Ключ параметра (латиница, цифры и _)'); if (!key) return;
    if (configState.template.some(function (p) { return p.key === key; })) { showMessage('Такой ключ уже есть', 'error'); return; }
    var label = prompt('Название параметра'); if (!label) return;
    var type = prompt('Тип: number, integer, text, enum, boolean', 'number');
    if (!['number', 'integer', 'text', 'enum', 'boolean'].includes(type)) { showMessage('Неизвестный тип', 'error'); return; }
    var p = { key: key, label: label, type: type };
    if (type === 'enum') p.choices = (prompt('Варианты через запятую') || '').split(',').map(function (x) { return x.trim(); }).filter(Boolean);
    if (type === 'number' || type === 'integer') {
        var min = prompt('Минимум (необязательно)'); var max = prompt('Максимум (необязательно)');
        if (min !== null && min !== '') p.min = Number(min);
        if (max !== null && max !== '') p.max = Number(max);
    }
    configState.template.push(p); renderConfigParameters(configState.values);
});
document.getElementById('configParameters').addEventListener('click', function (e) {
    if (!e.target.matches('[data-remove-param]')) return;
    configState.template.splice(Number(e.target.dataset.removeParam), 1); renderConfigParameters(configState.values);
});
document.getElementById('configSaveTemplate').addEventListener('click', function () {
    var productId = Number(document.getElementById('configProductSelect').value);
    if (!productId) { showMessage('Выберите изделие', 'error'); return; }
    // После сохранения изделие становится типовым сразу, без повторного выбора.
    apiRequest('/api/configuration/template/', 'POST', { product_id: productId, parameters: configState.template }).then(function () {
        if (Number(document.getElementById('configProductSelect').value) === productId) configState.hasTemplate = true;
        showMessage('Шаблон параметров сохранён');
    }).catch(function (error) { showMessage(error.message, 'error'); });
});
document.getElementById('configRuleForm').addEventListener('submit', function (e) {
    e.preventDefault();
    var productId = Number(document.getElementById('configProductSelect').value);
    try {
        var expression = JSON.parse(document.getElementById('configRuleExpression').value);
        apiRequest('/api/configuration/rules/', 'POST', { product_id: productId, name: document.getElementById('configRuleName').value, expression: expression }).then(function (rule) { configState.rules.push(rule); renderConfigRules(); e.target.reset(); }).catch(function (error) { showMessage(error.message, 'error'); });
    } catch (_) { showMessage('Проверьте JSON-выражение', 'error'); }
});
document.getElementById('configValidate').addEventListener('click', function () {
    var productId = Number(document.getElementById('configProductSelect').value);
    apiRequest('/api/configuration/check/', 'POST', { product_id: productId, parameters: collectConfigValues() }).then(function (result) { configState.variantId = null; showMessage(result.valid ? 'Конфигурация допустима' : 'Конфигурация не прошла проверку', result.valid ? 'success' : 'error'); }).catch(function (error) { configState.variantId = null; showMessage(error.message, 'error'); });
});
document.getElementById('configCreateVariant').addEventListener('click', function () {
    var productId = Number(document.getElementById('configProductSelect').value);
    apiRequest('/api/configuration/variants/', 'POST', { product_id: productId, parameters: collectConfigValues() }).then(function (variant) { configState.variantId = variant.id; showMessage('Вариант исполнения №' + variant.id + ' создан'); }).catch(function (error) { showMessage(error.message, 'error'); });
});
document.getElementById('orderForm').addEventListener('submit', function (e) {
    e.preventDefault();
    apiRequest('/api/orders/create/', 'POST', { number: document.getElementById('orderNumber').value, organization: document.getElementById('orderOrganization').value, contact: document.getElementById('orderContact').value, contact_info: document.getElementById('orderContactInfo').value, due_date: document.getElementById('orderDueDate').value || null }).then(function (order) { configState.orderId = order.id; e.target.reset(); loadOrders(); }).catch(function (error) { showMessage(error.message, 'error'); });
});
function loadOrders() { return apiRequest('/api/orders/').then(renderOrders); }
function renderOrders(orders) {
    configState.orders = orders;
    var select = document.getElementById('orderSelect');
    select.innerHTML = '<option value="">— Выберите заказ —</option>' + orders.map(function (o) { return '<option value="' + o.id + '" ' + (o.id === configState.orderId ? 'selected' : '') + '>' + escapeHtml(o.number) + ' — ' + escapeHtml(o.organization) + '</option>'; }).join('');
    document.getElementById('ordersList').innerHTML = renderTable([{ title: 'Заказ', render: function (o) { return escapeHtml(o.number); } }, { title: 'Организация', render: function (o) { return escapeHtml(o.organization || '—'); } }, { title: 'Срок', render: function (o) { return escapeHtml(o.due_date || '—'); } }, { title: 'Открыть', render: function (o) { return '<button type="button" data-open-order="' + o.id + '">Состав</button>'; } }], orders, 'Заказов пока нет');
}
document.getElementById('orderSelect').addEventListener('change', function () { configState.orderId = Number(this.value) || null; loadOrderDetail(); });
document.getElementById('ordersList').addEventListener('click', function (e) { if (e.target.dataset.openOrder) { configState.orderId = Number(e.target.dataset.openOrder); loadOrderDetail(); } });
function loadOrderDetail() {
    var orderId = configState.orderId;
    if (!orderId) { document.getElementById('orderLines').innerHTML = ''; return; }
    document.getElementById('orderSelect').value = orderId;
    return apiRequest('/api/orders/' + orderId + '/').then(function (order) {
        if (configState.orderId !== orderId) return;
        document.getElementById('orderLines').innerHTML = '<h4>Заказ ' + escapeHtml(order.number) + '</h4><button type="button" data-print-order>Печатная форма</button>' + renderTable([{ title: 'Изделие', render: function (r) { return escapeHtml(r.product_name); } }, { title: 'Вариант', render: function (r) { return r.variant_id ? '#' + r.variant_id + ' ' + escapeHtml(JSON.stringify(r.parameters)) : 'Без варианта'; } }, { title: 'Количество', render: function (r) { return '<input type="number" min="1" value="' + r.quantity + '" data-quantity="' + r.id + '"><button data-save-line="' + r.id + '">Сохранить</button> <button data-delete-line="' + r.id + '">Удалить</button>'; } }], order.lines, 'Позиции заказа не добавлены');
    }).catch(function (error) { showMessage(error.message, 'error'); });
}
document.getElementById('orderAddLine').addEventListener('click', function () {
    var productId = Number(document.getElementById('orderProductSelect').value), selected = document.getElementById('configProductSelect').value;
    if (!configState.orderId || !productId) { showMessage('Выберите заказ и изделие', 'error'); return; }
    var orderId = configState.orderId;
    var quantity = Number(document.getElementById('orderQuantity').value);
    if (!Number.isSafeInteger(quantity) || quantity < 1) { showMessage('Укажите целое количество больше нуля', 'error'); return; }
    var parameters = Number(selected) === productId ? collectConfigValues() : null;
    apiRequest('/api/configuration/' + productId + '/').then(function (data) {
        if (!data.has_template) return null;
        if (parameters === null) {
            var selector = document.getElementById('configProductSelect');
            selector.value = productId;
            loadConfigProduct(productId);
            throw new Error('Заполните параметры типового изделия и повторите добавление');
        }
        var configuration = { product_id: productId, parameters: parameters };
        return apiRequest('/api/configuration/check/', 'POST', configuration).then(function (result) {
            if (!result.valid) throw new Error('Конфигурация не прошла проверку');
            return apiRequest('/api/configuration/variants/', 'POST', configuration);
        });
    }).then(function (variant) {
        return apiRequest('/api/orders/' + orderId + '/lines/', 'POST', { product_id: productId, quantity: quantity, variant_id: variant ? variant.id : null });
    }).then(loadOrderDetail).catch(function (error) { showMessage(error.message, 'error'); });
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
    if (e.target.matches('[data-print-order]')) {
        apiRequest('/api/orders/' + configState.orderId + '/').then(printOrder).catch(function (error) { showMessage(error.message, 'error'); });
        return;
    }
    var id = e.target.dataset.saveLine || e.target.dataset.deleteLine;
    if (!id) return;
    var req = e.target.dataset.deleteLine ? apiRequest('/api/orders/lines/' + id + '/', 'DELETE') : apiRequest('/api/orders/lines/' + id + '/', 'PUT', { quantity: Number(document.querySelector('[data-quantity="' + id + '"]').value) });
    req.then(loadOrderDetail).catch(function (error) { showMessage(error.message, 'error'); });
});
