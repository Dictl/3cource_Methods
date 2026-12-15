// Общие функции для всех вкладок

var messageBox = document.getElementById('messageBox');

// Названия типов изделий (таблица product_type)
var PRODUCT_TYPES = {
    material: 'Материал',
    purchased: 'Покупное изделие',
    part: 'Деталь',
    assembly: 'Сборочная единица',
    kit: 'Комплект',
    complex: 'Комплекс'
};

function productTypeName(code) {
    return PRODUCT_TYPES[code] || code || '—';
}

function escapeHtml(value) {
    if (value === null || value === undefined) return '';
    return String(value)
        .replace(/&/g, '&amp;')
        .replace(/</g, '&lt;')
        .replace(/>/g, '&gt;')
        .replace(/"/g, '&quot;')
        .replace(/'/g, '&#39;');
}

// Полный доступ ко всем разделам — только у суперпользователя.
// Обычный пользователь работает в режиме просмотра (заказы и подтверждение конфигурации — по-прежнему доступны).
function isSuperuser() {
    return !!(document.body && document.body.classList.contains('superuser'));
}

// Число без лишних нулей: 0.440000 -> 0,44
function formatNumber(value) {
    if (value === null || value === undefined || value === '') return '—';
    var n = Number(value);
    if (isNaN(n)) return escapeHtml(value);
    // Для очень малых ненулевых значений показываем значащие знаки,
    // чтобы они не превращались в 0 (например, 0,000001 кг)
    var maxDigits = 4;
    var abs = Math.abs(n);
    if (abs > 0 && abs < 0.01) {
        maxDigits = Math.min(10, Math.max(4, Math.ceil(-Math.log10(abs)) + 3));
    }
    return n.toLocaleString('ru-RU', { maximumFractionDigits: maxDigits });
}

// ---------- Уведомления (toast) ----------

function showMessage(text, type) {
    var cls = type === 'error' ? 'error' : (type === 'delete' ? 'delete' : 'success');
    // Одинаковые сообщения не копим: заменяем прежнее таким же
    if (messageBox) {
        Array.prototype.slice.call(messageBox.querySelectorAll('.toast')).forEach(function (old) {
            if (old.dataset.message === String(text) && old.classList.contains('toast-' + cls)) {
                old.remove();
            }
        });
    }
    var toast = document.createElement('div');
    toast.className = 'toast toast-' + cls;
    toast.dataset.message = String(text);
    if (cls !== 'success') toast.setAttribute('role', 'alert');

    var span = document.createElement('span');
    span.textContent = text;
    toast.appendChild(span);

    var close = document.createElement('button');
    close.type = 'button';
    close.className = 'toast-close';
    close.setAttribute('aria-label', 'Закрыть уведомление');
    close.title = 'Закрыть';
    close.innerHTML = '&times;';
    close.addEventListener('click', function () { toast.remove(); });
    toast.appendChild(close);

    messageBox.appendChild(toast);

    if (cls === 'success') {
        window.setTimeout(function () {
            if (toast.isConnected) toast.remove();
        }, 4500);
    }
}

function clearMessage() {
    if (messageBox) messageBox.innerHTML = '';
}

// ---------- Ошибки валидации у полей ----------

function markFieldError(el, message) {
    if (!el || !el.classList) return;
    el.classList.add('field-invalid');
    el.setAttribute('aria-invalid', 'true');
    if (el.__fieldError) {
        el.__fieldError.textContent = message || 'Проверьте значение поля';
        return;
    }
    var msg = document.createElement('div');
    msg.className = 'field-error-msg';
    msg.textContent = message || 'Проверьте значение поля';
    var group = el.closest('.labeled-field, .parameter-create-field');
    if (group) {
        // Ошибка — всплывающей подписью сверху, чтобы не сдвигать строку формы
        group.appendChild(msg);
    } else {
        el.insertAdjacentElement('afterend', msg);
    }
    el.__fieldError = msg;
}

function clearFieldError(el) {
    if (!el || !el.classList) return;
    el.classList.remove('field-invalid');
    el.removeAttribute('aria-invalid');
    if (el.__fieldError) {
        el.__fieldError.remove();
        el.__fieldError = null;
    }
}

document.addEventListener('invalid', function (e) {
    var el = e.target;
    if (!el || !el.matches || !el.matches('input, select, textarea')) return;
    markFieldError(el, el.validationMessage || 'Заполните обязательное поле');
    e.preventDefault();
    if (!window.__invalidFocusTimer) {
        window.__invalidFocusTimer = window.setTimeout(function () {
            window.__invalidFocusTimer = null;
            var first = document.querySelector('.field-invalid');
            if (first && first.focus) first.focus();
        }, 0);
    }
}, true);

document.addEventListener('input', function (e) {
    if (e.target && e.target.classList && e.target.classList.contains('field-invalid')) {
        clearFieldError(e.target);
    }
});

document.addEventListener('change', function (e) {
    if (e.target && e.target.classList && e.target.classList.contains('field-invalid')) {
        clearFieldError(e.target);
    }
});

// ---------- Сеть ----------

function getCookie(name) {
    var cookies = document.cookie ? document.cookie.split(';') : [];
    for (var i = 0; i < cookies.length; i++) {
        var cookie = cookies[i].trim();
        if (cookie.substring(0, name.length + 1) === name + '=') {
            return decodeURIComponent(cookie.substring(name.length + 1));
        }
    }
    return null;
}

// Пока запрос на изменение выполняется, кнопка, на которую нажали, блокируется
function startButtonBusy(btn) {
    if (!btn || btn.disabled) return null;
    var count = Number(btn.dataset.busyCount || 0) + 1;
    btn.dataset.busyCount = String(count);
    if (count === 1) {
        btn.dataset.origHtml = btn.innerHTML;
        var deleting = btn.classList.contains('danger') || /удал/i.test(btn.dataset.origHtml || '');
        btn.textContent = deleting ? 'Удаление…' : 'Сохранение…';
        btn.disabled = true;
    }
    return btn;
}

function releaseButtonBusy(btn) {
    if (!btn || !btn.isConnected) return;
    var count = (Number(btn.dataset.busyCount) || 1) - 1;
    btn.dataset.busyCount = String(Math.max(count, 0));
    if (count <= 0) {
        btn.disabled = false;
        if (btn.dataset.origHtml !== undefined) {
            btn.innerHTML = btn.dataset.origHtml;
            delete btn.dataset.origHtml;
        }
    }
}

// Запрос к API. Сервер отвечает {ok: true, data: ...} или {ok: false, error: "..."}
function apiRequest(url, method, body) {
    var m = (method || 'GET').toUpperCase();
    var opts = { method: m, headers: {} };
    if (m !== 'GET') {
        opts.headers['X-CSRFToken'] = getCookie('csrftoken');
    }
    if (body !== undefined) {
        opts.headers['Content-Type'] = 'application/json';
        opts.body = JSON.stringify(body);
    }

    var busyBtn = null;
    if (m !== 'GET') {
        var ae = document.activeElement;
        if (ae && ae.tagName === 'BUTTON' && ae.isConnected) {
            busyBtn = startButtonBusy(ae);
        }
    }

    var request = fetch(url, opts);
    var timeout = new Promise(function (_, reject) {
        window.setTimeout(function () {
            reject(new Error('Превышено время ожидания ответа сервера'));
        }, 15000);
    });

    return Promise.race([request, timeout])
        .then(function (res) {
            if (res.status === 401 || res.redirected && res.url.indexOf('/login/') !== -1) {
                window.location.href = '/login/?next=' + encodeURIComponent(window.location.pathname);
                throw new Error('Требуется авторизация');
            }
            return res.json().catch(function () {
                throw new Error('Сервер вернул ошибку ' + res.status);
            });
        })
        .then(function (data) {
            if (data.ok) return data.data;
            throw new Error(data.error || 'Ошибка API');
        })
        .then(function (data) {
            releaseButtonBusy(busyBtn);
            return data;
        }, function (err) {
            releaseButtonBusy(busyBtn);
            throw err;
        });
}

// Простая таблица: columns = [{title: 'Название', render: function(row) {...}, num: true}]
function renderTable(columns, rows, emptyText, tableClass) {
    if (!rows || !rows.length) {
        return '<p class="muted">' + (emptyText || 'Нет данных') + '</p>';
    }

    var html = '<div class="table-wrap"><table' + (tableClass ? ' class="' + tableClass + '"' : '') + '><thead><tr>';
    columns.forEach(function (col) {
        html += '<th' + (col.className ? ' class="' + col.className + '"' : '') + '>' + col.title + '</th>';
    });
    html += '</tr></thead><tbody>';

    rows.forEach(function (row) {
        html += '<tr>';
        columns.forEach(function (col) {
            var classes = [];
            if (col.num) classes.push('num');
            if (col.className) classes.push(col.className);
            html += '<td' + (classes.length ? ' class="' + classes.join(' ') + '"' : '') + '>'
                + col.render(row) + '</td>';
        });
        html += '</tr>';
    });

    html += '</tbody></table></div>';
    return html;
}

// ---------- Вкладки ----------

var tabLoaders = {}; // каждая вкладка может зарегистрировать функцию загрузки

var TAB_TITLES = {
    catalog: 'Каталог',
    bom: 'Спецификация (BOM)',
    route: 'Маршрут (техпроцесс)',
    configurator: 'Конфигуратор',
    orders: 'Заказы',
    refs: 'Справочники'
};
var BASE_TITLE = 'Классификатор изделий';

function showTab(name) {
    var tabs = document.querySelectorAll('.tab');
    for (var i = 0; i < tabs.length; i++) {
        tabs[i].hidden = tabs[i].id !== 'tab-' + name;
    }
    var buttons = document.querySelectorAll('.tab-btn');
    for (var j = 0; j < buttons.length; j++) {
        var active = buttons[j].getAttribute('data-tab') === name;
        buttons[j].classList.toggle('active', active);
        buttons[j].setAttribute('aria-selected', active ? 'true' : 'false');
        buttons[j].tabIndex = active ? 0 : -1;
    }
    document.title = TAB_TITLES[name] ? TAB_TITLES[name] + ' — ' + BASE_TITLE : BASE_TITLE;
    clearMessage();
    if (['bom', 'route', 'refs'].indexOf(name) !== -1) setTimeout(fitBomAddFormWidths, 0);
    if (tabLoaders[name]) tabLoaders[name]();
}

document.querySelector('.tabs').addEventListener('click', function (e) {
    var btn = e.target.closest('.tab-btn');
    if (!btn) return;
    location.hash = btn.getAttribute('data-tab');
});

// Стрелки на клавиатуре переключают вкладки
document.querySelector('.tabs').addEventListener('keydown', function (e) {
    if (['ArrowLeft', 'ArrowRight', 'Home', 'End'].indexOf(e.key) === -1) return;
    var tabs = Array.prototype.slice.call(document.querySelectorAll('.tab-btn'));
    var idx = tabs.indexOf(document.activeElement);
    if (idx === -1) return;
    e.preventDefault();
    var next = idx;
    if (e.key === 'ArrowRight') next = (idx + 1) % tabs.length;
    else if (e.key === 'ArrowLeft') next = (idx - 1 + tabs.length) % tabs.length;
    else if (e.key === 'Home') next = 0;
    else if (e.key === 'End') next = tabs.length - 1;
    tabs[next].focus();
    tabs[next].click();
});

// Адрес вида #bom/15 открывает вкладку bom и изделие 15
window.addEventListener('hashchange', openTabFromHash);

function openTabFromHash() {
    var parts = location.hash.replace('#', '').split('/');
    if (parts[0] === 'product' && parts[1]) {
        showTab('catalog');
        if (typeof loadProductCard === 'function') {
            loadProductCard(parseInt(parts[1], 10));
        }
        return;
    }
    var tab = document.getElementById('tab-' + parts[0]) ? parts[0] : 'catalog';
    showTab(tab);
    if (tab === 'catalog' && typeof closeProductCard === 'function') {
        closeProductCard();
    }
    if (tab === 'bom' && parts[1]) {
        selectBomProduct(parseInt(parts[1], 10));
    }
}

// ---------- Навигация по длинным вкладкам ----------

function highlightSectionNav(nav) {
    var buttons = Array.prototype.slice.call(nav.querySelectorAll('[data-scroll-to]'));
    if (!buttons.length) return;
    var offset = (parseInt(getComputedStyle(document.documentElement).getPropertyValue('--header-h'), 10) || 84) + 24;
    var current = null;
    buttons.forEach(function (btn) {
        var target = document.getElementById(btn.getAttribute('data-scroll-to'));
        if (target && target.getBoundingClientRect().top <= offset) current = btn;
    });
    buttons.forEach(function (btn) {
        btn.classList.toggle('active', btn === current);
    });
}

document.addEventListener('click', function (e) {
    var btn = e.target.closest('[data-scroll-to]');
    if (!btn) return;
    var target = document.getElementById(btn.getAttribute('data-scroll-to'));
    if (target) {
        var nav = btn.closest('.section-nav');
        if (nav) {
            nav.querySelectorAll('[data-scroll-to]').forEach(function (b) { b.classList.remove('active'); });
            btn.classList.add('active');
        }
        target.scrollIntoView({ behavior: 'smooth', block: 'start' });
    }
});

(function initSectionNavHighlight() {
    var ticking = false;
    window.addEventListener('scroll', function () {
        if (ticking) return;
        ticking = true;
        window.requestAnimationFrame(function () {
            ticking = false;
            document.querySelectorAll('.section-nav').forEach(function (nav) {
                highlightSectionNav(nav);
            });
        });
    }, { passive: true });
})();

// Переход в «Справочники» и прокрутка к нужному разделу (например, из карточки изделия)
function openRefsSection(sectionId) {
    showTab('refs');
    if (location.hash !== '#refs') {
        try {
            history.replaceState(null, '', location.pathname + location.search + '#refs');
        } catch (e) {
            location.hash = 'refs';
        }
    }
    function scrollToTarget() {
        var target = document.getElementById(sectionId);
        if (target) target.scrollIntoView({ behavior: 'smooth', block: 'start' });
    }
    // таблицы справочников подгружаются асинхронно, поэтому прокручиваем ещё раз после загрузки
    window.setTimeout(scrollToTarget, 150);
    window.setTimeout(scrollToTarget, 700);
    window.setTimeout(scrollToTarget, 1300);
}

document.addEventListener('click', function (e) {
    var link = e.target.closest('[data-open-refs]');
    if (!link) return;
    e.preventDefault();
    openRefsSection(link.getAttribute('data-open-refs'));
});

// ---------- Подписи над полями (вместо исчезающих placeholder) ----------

var FIELD_LABELS = {
    orderNumber: 'Номер заказа',
    orderOrganization: 'Организация',
    orderContact: 'Контактное лицо',
    orderContactInfo: 'Телефон или e-mail',
    orderDueDate: 'Срок изготовления',
    modName: 'Название модификации',
    modDesignation: 'Обозначение',
    changeDescription: 'Описание изменения',
    routeNameInput: 'Название маршрута',
    routeOpName: 'Название операции',
    routeOpResult: 'Состояние после операции',
    unitName: 'Название единицы',
    unitSymbol: 'Обозначение',
    unitFactor: 'Коэффициент',
    unitOffset: 'Смещение',
    parameterName: 'Название параметра',
    parameterMin: 'Минимум',
    parameterMax: 'Максимум',
    parameterGroup: 'Группа параметров',
    enumDescription: 'Название перечисления',
    enumValue: 'Новое значение',
    operationClassName: 'Название класса операций',
    workCenterName: 'Название цеха, участка или ГРЦ',
    professionName: 'Название профессии',
    professionGrade: 'Разряд',
    professionRate: 'Ставка, руб/ч',
    toolingDesignation: 'Обозначение',
    toolingName: 'Название',
    unitDimensionSelect: 'Размерность',
    parameterClassSelect: 'Класс',
    parameterType: 'Тип значения',
    parameterUnitSelect: 'Единица измерения',
    parameterOverrides: 'Переопределяет параметр',
    enumClassSelect: 'Класс',
    enumDefinitionSelect: 'Перечисление',
    operationClassParentSelect: 'Родительский класс',
    workCenterParentSelect: 'Родительская группа',
    toolingType: 'Тип',
    bomComponentSelect: 'Компонент',
    bomItemUnitSelect: 'Единица измерения',
    routeOpClass: 'Класс операции',
    routeOpGroup: 'Группа рабочих центров',
    routeOpProfession: 'Профессия',
    routeOpTimeUnit: 'Единица времени'
};

// Поля форм (BOM, модификация, маршрут) — по ширине подписи сверху
function fitBomAddFormWidths() {
    var scopes = [
        { root: document.getElementById('bomAddItemForm'), fitSelects: true },
        { root: document.getElementById('bomModForm'), fitSelects: true },
        { root: document.getElementById('configParameters'), fitSelects: false },
        { root: document.getElementById('tab-route'), fitSelects: false },
        { root: document.getElementById('tab-refs'), fitSelects: false }
    ];
    scopes.forEach(function (scope) {
        var root = scope.root;
        if (!root) return;
        Array.prototype.slice.call(root.querySelectorAll('.labeled-field')).forEach(function (wrapper) {
            var caption = wrapper.querySelector('.field-caption, label');
            var control = wrapper.querySelector('input, select, textarea');
            if (!caption || !control) return;
            if (control.id === 'bomComponentSelect') {
                wrapper.style.width = '360px';
                control.style.width = '100%';
                return;
            }
            // В маршруте выпадающие списки оставляем по ширине вариантов
            if (control.tagName === 'SELECT' && !scope.fitSelects) return;

            var range = document.createRange();
            range.selectNodeContents(caption);
            var textWidth = range.getBoundingClientRect().width;
            if (!textWidth) return;
            wrapper.style.width = Math.max(60, Math.ceil(textWidth) + 4) + 'px';
            control.style.width = '100%';
        });
    });
}

function enhanceFormFields(scope) {
    var root = scope && scope.querySelectorAll ? scope : document;
    var selector = '.form-row input, .form-row select, .form-row textarea';
    var controls = Array.prototype.slice.call(root.querySelectorAll(selector));
    if (root.matches && root.matches(selector)) controls.push(root);

    controls.forEach(function (el) {
        if (el.closest('.labeled-field') || el.closest('label')) return;
        var type = (el.getAttribute('type') || '').toLowerCase();
        if (['checkbox', 'radio', 'hidden', 'file'].indexOf(type) !== -1) return;
        if (el.id && document.querySelector('label[for="' + el.id + '"]')) return;

        // Поля без id (динамические формы вроде «Своё значение (необязательно)»)
        // не оборачиваем: они остаются в строке по центру и не ломают выравнивание
        if (!el.id) return;
        var caption = '';
        if (FIELD_LABELS[el.id]) {
            caption = FIELD_LABELS[el.id];
        } else if (el.tagName !== 'SELECT') {
            caption = (el.getAttribute('placeholder') || '').trim();
        }
        if (!caption) return;

        var wrapper = document.createElement('label');
        wrapper.className = 'labeled-field';
        if (el.id) wrapper.htmlFor = el.id;
        var cap = document.createElement('span');
        cap.className = 'field-caption';
        cap.textContent = caption;
        el.parentNode.insertBefore(wrapper, el);
        wrapper.appendChild(cap);
        wrapper.appendChild(el);
        if (el.hasAttribute('placeholder')) el.removeAttribute('placeholder');
    });

    // Готовые пары «label + поле» внутри строки формы тоже поднимаем над полем
    var labels = Array.prototype.slice.call(root.querySelectorAll('.form-row label[for]'));
    if (root.matches && root.matches('.form-row label[for]')) labels.push(root);
    labels.forEach(function (label) {
        if (label.closest('.labeled-field')) return;
        if (label.querySelector('input, select, textarea')) return;
        var control = label.htmlFor ? document.getElementById(label.htmlFor) : null;
        if (!control || control.closest('.labeled-field')) return;
        if (label.nextElementSibling !== control) return;
        var wrap = document.createElement('div');
        wrap.className = 'labeled-field';
        label.parentNode.insertBefore(wrap, label);
        wrap.appendChild(label);
        wrap.appendChild(control);
    });

    fitBomAddFormWidths();
}

// Динамически добавленные формы тоже получают подписи
(function observeForms() {
    if (!document.body || !window.MutationObserver) return;
    var observer = new MutationObserver(function (mutations) {
        mutations.forEach(function (m) {
            m.addedNodes.forEach(function (node) {
                if (node.nodeType !== 1 || !node.querySelectorAll) return;
                if (node.matches('.labeled-field') || (node.closest && node.closest('.labeled-field'))) return;
                enhanceFormFields(node);
            });
        });
    });
    observer.observe(document.body, { childList: true, subtree: true });
})();

// ---------- Модальные окна: aria, фокус на первом поле, Esc ----------

document.querySelectorAll('.modal').forEach(function (modalEl) {
    if (!modalEl.getAttribute('role')) modalEl.setAttribute('role', 'dialog');
    modalEl.setAttribute('aria-modal', 'true');
    new MutationObserver(function () {
        if (modalEl.hidden) return;
        var first = modalEl.querySelector('input:not([type="hidden"]):not([disabled]), select:not([disabled]), textarea:not([disabled]), button:not([disabled])');
        if (first && first.focus) {
            try { first.focus(); } catch (e) {}
        }
    }).observe(modalEl, { attributes: true, attributeFilter: ['hidden'] });
});

document.addEventListener('keydown', function (e) {
    if (e.key !== 'Escape') return;
    var anyVisible = false;
    document.querySelectorAll('.modal').forEach(function (modalEl) {
        if (!modalEl.hidden) { modalEl.hidden = true; }
    });
    document.querySelectorAll('.modal').forEach(function (modalEl) {
        if (!modalEl.hidden) anyVisible = true;
    });
    if (!anyVisible) {
        var overlay = document.getElementById('overlay');
        if (overlay) overlay.hidden = true;
    }
});

// ---------- Размер шапки для отступов скролла ----------

function updateHeaderHeight() {
    var header = document.querySelector('.header');
    if (header) {
        document.documentElement.style.setProperty('--header-h', header.offsetHeight + 'px');
    }
}
window.addEventListener('resize', updateHeaderHeight);
window.addEventListener('load', updateHeaderHeight);
updateHeaderHeight();

// ---------- Переключение светлой / тёмной темы ----------

(function () {
    var btn = document.getElementById('themeToggle');
    if (!btn) return;
    var root = document.documentElement;

    btn.addEventListener('click', function () {
        var dark = root.getAttribute('data-theme') === 'dark';
        var next = dark ? 'light' : 'dark';
        if (next === 'dark') {
            root.setAttribute('data-theme', 'dark');
        } else {
            root.removeAttribute('data-theme');
        }
        try {
            localStorage.setItem('mispris-theme', next);
        } catch (e) {}
    });
})();

// Подписи для полей, которые уже есть в DOM на момент загрузки
enhanceFormFields(document);

// ---------- Обычный пользователь: поля справочников/шаблонов только для просмотра ----------

function applyReadOnlyFields(scope) {
    if (isSuperuser()) return;
    var root = scope && scope.querySelectorAll ? scope : document;
    var selector = '#tab-refs input, #tab-refs select, #tab-refs textarea, ' +
        '#productCard input, #productCard select, #productCard textarea, ' +
        '#bomTree .bom-cell-input, ' +
        '#configSlots input, #configSlots select, ' +
        '#routeOperations .route-operation input, #routeOperations .route-operation select, #routeOperations .route-operation textarea';
    var elements = Array.prototype.slice.call(root.querySelectorAll(selector));
    if (root.matches && root.matches(selector)) elements.push(root);
    elements.forEach(function (el) {
        if (el.dataset.readOnlyLocked === '1') return;
        var type = (el.getAttribute('type') || '').toLowerCase();
        if (el.tagName === 'SELECT' || (el.tagName === 'INPUT' && (type === 'checkbox' || type === 'radio'))) {
            el.disabled = true;
        } else {
            el.readOnly = true;
            el.tabIndex = -1;
        }
        el.dataset.readOnlyLocked = '1';
    });
}

(function initReadOnlyFields() {
    if (!document.body || !window.MutationObserver) return;
    applyReadOnlyFields(document);
    var observer = new MutationObserver(function (mutations) {
        if (isSuperuser()) return;
        mutations.forEach(function (mutation) {
            Array.prototype.forEach.call(mutation.addedNodes, function (node) {
                if (node.nodeType === 1) applyReadOnlyFields(node);
            });
        });
    });
    observer.observe(document.body, { childList: true, subtree: true });
})();
