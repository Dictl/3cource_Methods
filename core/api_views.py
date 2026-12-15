import json
import re
from datetime import date
from decimal import Decimal
from math import isfinite
from django.shortcuts import get_object_or_404
from django.http import JsonResponse
from django.views.decorators.http import require_http_methods
from core.models import (
    ClassifierNode, Product, EnumDefinition, EnumValue, ProductAttributeValue,
    ParameterDefinition, ProductParameterValue, ParameterNumericConstraint,
    Unit, UnitDimension, ConfigurationTemplate, ConfigurationRule,
    ConfigurationFunction, ConfigurationVariant, CustomerOrder, CustomerOrderLine,
    ConfigurationSlot, ConfigurationVariantComponent, ConfigurationDefaultRule,
    ConstraintFunction, ConstraintArgument
)
from django.db import connection, DatabaseError, transaction
from django.views.decorators.csrf import csrf_exempt
from django.db.models import Count

from .service import (
    add_category,
    add_product,
    base_output,
    base_product_output,
    build_tree_with_levels,
    display_parent_product,
    move_category,
    reorder_category,
    search_child_nodes,
    search_delete_category,
    search_delete_product,
    search_parent_nodes,
    has_children,
    get_enum_definition_with_values,
    get_all_enums_with_values,
    reorder_enum_value,
    create_enum_definition,
    add_enum_value,
    update_enum_value,
    delete_enum_value,
    delete_enum_definition,
    enum_definitions_for_class_tree,
    assign_enum_value_to_product,
    product_attribute_values_output,
    get_product_enums,
    delete_product_attribute,
    update_product_attribute,
    get_all_parameter_definition,
    get_class_parameters_with_inheritance,
    create_unit_dimension,
    delete_unit_dimension,
    create_unit,
    delete_unit,
    create_parameter_definition,
    delete_parameter_definition,
    update_parameter_definition,
    create_product_parameter_value,
    update_product_parameter_value,
    delete_product_parameter_value,
    find_products_with_params_and_attrs,
    filter_products_by_parameters,
    filter_products_by_parameters_without_class,
    list_bom_items,
    create_bom_item,
    update_bom_item,
    delete_bom_item,
    find_bom,
    calc_bom,
    calc_bom_by_class,
    calc_bom_classes,
    create_modification,
    register_change,
    get_bom_changes,
    get_bom_change_log,
    get_product_relations,
    find_route_deep,
    find_no_route,
    mr_q,
    sum_mr,
    route_operations_report,
    calc_labor,
    calc_cost,
    save_configuration_slots,
    get_effective_class_parameters,
    import_classifier,
)
from .service import (
    get_routable_products, get_routes, get_route_details,
    create_route, update_route, delete_route,
    create_route_operation, update_route_operation, move_route_operation, delete_route_operation,
    add_operation_tool, update_operation_tool, delete_operation_tool,
    add_operation_material, update_operation_material, delete_operation_material,
)

def _json_error(message, status=400):
    return JsonResponse({"ok": False, "error": message}, status=status)


"Текст ошибки БД: сначала сообщение RAISE EXCEPTION, потом общий текст исключения"
def _db_message(e):
    diag = getattr(e.__cause__, "diag", None)
    return diag.message_primary if diag and diag.message_primary else str(e)


def _parse_json(request):
    try:
        return json.loads(request.body.decode("utf-8"))
    except (TypeError, ValueError):
        raise ValueError("Некорректный JSON")


def _order_date(value, required=True):
    if value is None or value == "":
        if required:
            raise ValueError("Укажите срок изготовления")
        return None
    try:
        result = date.fromisoformat(value)
    except (TypeError, ValueError) as exc:
        raise ValueError("Укажите дату в формате ГГГГ-ММ-ДД") from exc
    if result < date.today():
        raise ValueError("Срок изготовления не может быть раньше сегодняшней даты")
    return result


def _order_quantity(value):
    if type(value) is not int or not 0 < value <= 2147483647:
        raise ValueError("Количество должно быть положительным целым числом")
    return value


def _validate_order_contact(contact_info):
    value = (contact_info or "").strip()
    if not value:
        raise ValueError("Укажите телефон или e-mail")
    email = re.fullmatch(r"[^\s@]+@[^\s@]+\.[^\s@]+", value)
    phone_digits = re.sub(r"\D", "", value)
    phone = bool(re.fullmatch(r"[\d\s()+-]+", value)) and 10 <= len(phone_digits) <= 15
    if not email and not phone:
        raise ValueError("Укажите корректный телефон или e-mail")
    return value


def _next_order_number():
    year = date.today().year
    prefix = "ЗК-%d-" % year
    with connection.cursor() as cursor:
        cursor.execute("SELECT pg_advisory_xact_lock(hashtext(%s))", ["customer-order-number-" + str(year)])
        cursor.execute("SELECT number FROM customer_order WHERE number LIKE %s", [prefix + "%"])
        maximum = 0
        for (number,) in cursor.fetchall():
            match = re.fullmatch(re.escape(prefix) + r"(\d{4,})", number)
            if match:
                maximum = max(maximum, int(match.group(1)))
    return prefix + str(maximum + 1).zfill(4)


def _order_line_data(line):
    return {"id": line.id, "product_id": line.product_id, "product_name": line.product.name,
            "variant_id": line.variant_id, "parameters": line.variant.parameters if line.variant_id else None,
            "quantity": line.quantity}


def _order_privileged(request):
    user = getattr(request, "user", None)
    return bool(user and getattr(user, "is_superuser", False))


def _ensure_order_editable(order, request):
    if getattr(order, "status", "new") == "in_progress" and not _order_privileged(request):
        raise ValueError("Заказ подтверждён и находится в процессе — изменения доступны только суперпользователю")


def _order_data(order, include_lines=False):
    data = {"id": order.id, "number": order.number, "organization": order.organization,
            "contact": order.contact, "contact_info": order.contact_info,
            "due_date": order.due_date.isoformat() if order.due_date else None,
            "status": getattr(order, "status", "new") or "new",
            "created_at": order.created_at.isoformat()}
    if include_lines:
        data["lines"] = [_order_line_data(line) for line in order.customerorderline_set.select_related("product", "variant").order_by("id")]
    return data


def _configuration_slots_data(product_id):
    slots = (ConfigurationSlot.objects.filter(product_id=product_id)
             .select_related("classifier_node").order_by("position_no", "id"))
    return [{
        "id": slot.id, "key": slot.key, "label": slot.label,
        "classifier_node_id": slot.classifier_node_id,
        "classifier_node_name": slot.classifier_node.name,
        "is_required": slot.is_required,
        "quantity": float(slot.quantity),
        "position_no": slot.position_no,
        "parameters": get_effective_class_parameters(slot.classifier_node_id),
    } for slot in slots]


def _configuration_slots_map(product_id):
    return {
        slot.key: {row["param_id"]: row["value_type"]
                   for row in get_effective_class_parameters(slot.classifier_node_id)}
        for slot in ConfigurationSlot.objects.filter(product_id=product_id)
    }


def _constant_text(constant):
    if constant is None:
        return ""
    if constant.value_type == "int":
        return str(constant.value_int)
    if constant.value_type == "real":
        return format(constant.value_real.normalize(), "f").replace(".", ",")
    if constant.value_type == "str":
        return constant.value_str or ""
    if constant.value_type == "bool":
        return "да" if constant.value_bool else "нет"
    if constant.value_type == "list":
        return ", ".join(str(value) for value in (constant.value_list or []))
    return ""


def _constraint_arguments_data(product_id, rules):
    """Аргументы правил из нормализованных таблиц FUN_COMP1/ARG_FUN1/CONST111."""
    rule_ids = [rule["id"] for rule in rules]
    result = {rule_id: [] for rule_id in rule_ids}
    functions = {row.id: row.source_id for row in
                 ConstraintFunction.objects.filter(source="rule", source_id__in=rule_ids)}
    if not functions:
        return result
    arguments = (ConstraintArgument.objects.filter(function_id__in=list(functions))
                 .select_related("constant", "parameter_definition")
                 .order_by("function_id", "position_no"))
    slots = {slot["key"]: slot for slot in _configuration_slots_data(product_id)}
    template = ConfigurationTemplate.objects.filter(product_id=product_id).first()
    template_labels = {item.get("key"): item.get("label") or item.get("key")
                       for item in (template.parameters if template else [])}
    param_ids = [argument.parameter_definition_id for argument in arguments if argument.parameter_definition_id]
    param_names = {row.id: row.name for row in ParameterDefinition.objects.filter(id__in=param_ids)}
    for argument in arguments:
        if argument.argument_kind == "param":
            label = template_labels.get(argument.param_key, argument.param_key or "")
        elif argument.argument_kind == "slot_param":
            slot = slots.get(argument.slot_key)
            slot_label = slot["label"] if slot else (argument.slot_key or "")
            label = f"{slot_label}.{param_names.get(argument.parameter_definition_id, '')}".rstrip(".")
        elif argument.argument_kind == "const":
            label = _constant_text(argument.constant)
        elif argument.argument_kind == "total_weight":
            label = "Вес сборки"
        elif argument.argument_kind == "call":
            label = "вызов функции"
        else:
            label = argument.param_key or ""
        result[functions[argument.function_id]].append({
            "position_no": argument.position_no, "path": argument.path,
            "kind": argument.argument_kind, "label": label,
        })
    return result


@require_http_methods(["GET"])
def api_configuration(request, product_id):
    template = ConfigurationTemplate.objects.filter(product_id=product_id).first()
    rules = list(ConfigurationRule.objects.filter(product_id=product_id).values("id", "name", "expression", "description"))
    arguments = _constraint_arguments_data(product_id, rules)
    for rule in rules:
        rule["arguments"] = arguments[rule["id"]]
    functions = list(ConfigurationFunction.objects.order_by("id").values("id", "name", "arguments", "return_type", "expression"))
    return JsonResponse({"ok": True, "data": {
        "template": template.parameters if template else [],
        "has_template": template is not None,
        "rules": rules, "functions": functions,
        "slots": _configuration_slots_data(product_id),
    }})


_CONFIGURATION_TYPES = {"number": "number", "integer": "number", "text": "text",
                        "enum": "text", "boolean": "boolean"}
_CONFIGURATION_FUNCTION_TYPES = {"number", "integer", "text", "boolean"}
_PARAMETER_VALUE_TYPES = {"int": "number", "real": "number", "str": "text", "enum": "text"}


def _configuration_function_map():
    return {
        row["id"]: row for row in ConfigurationFunction.objects.all()
        .values("id", "name", "arguments", "return_type", "expression")
    }


def _validate_configuration_expression(expression, parameters, functions, formal_arguments=None, depth=0, allow_parameters=True, slots=None):
    if depth > 32 or not isinstance(expression, dict):
        raise ValueError("Некорректное или слишком вложенное выражение")
    formal_arguments = formal_arguments or {}
    if set(expression) == {"slot_param"}:
        if not allow_parameters:
            raise ValueError("Ссылка на параметр компонента допустима только в правилах изделия")
        ref = expression["slot_param"]
        if not isinstance(ref, dict) or not isinstance(ref.get("slot"), str) or type(ref.get("param_id")) is not int:
            raise ValueError("Некорректная ссылка на параметр компонента")
        slots = slots or {}
        if ref["slot"] not in slots:
            raise ValueError("Правило ссылается на неизвестную позицию шаблона")
        if ref["param_id"] not in slots[ref["slot"]]:
            raise ValueError("Правило ссылается на неизвестный параметр компонента")
        return _PARAMETER_VALUE_TYPES[slots[ref["slot"]][ref["param_id"]]]
    if set(expression) == {"total_weight"}:
        if not allow_parameters:
            raise ValueError("Вес сборки допустим только в правилах изделия")
        return "number"
    if set(expression) == {"param"}:
        key = expression["param"]
        if not allow_parameters or not isinstance(key, str) or key not in parameters:
            raise ValueError("Выражение содержит неизвестный параметр")
        return _CONFIGURATION_TYPES[parameters[key]]
    if set(expression) == {"arg"}:
        key = expression["arg"]
        if not isinstance(key, str) or key not in formal_arguments:
            raise ValueError("Выражение содержит неизвестный формальный аргумент")
        return _CONFIGURATION_TYPES[formal_arguments[key]]
    if set(expression) == {"const"}:
        value = expression["const"]
        if isinstance(value, bool):
            return "boolean"
        if isinstance(value, (int, float)):
            return "number"
        if isinstance(value, str):
            return "text"
        if isinstance(value, list) and all(isinstance(item, (str, int, float, bool)) for item in value):
            return "list"
        raise ValueError("Константа должна быть числом, строкой, логическим значением или списком")
    if set(expression) == {"call", "args"}:
        try:
            function = functions[int(expression["call"])]
        except (KeyError, TypeError, ValueError):
            raise ValueError("Вызвана неизвестная функция ограничения")
        actuals = expression["args"]
        formals = function["arguments"]
        if not isinstance(actuals, list) or len(actuals) != len(formals):
            raise ValueError("Неверное количество аргументов функции «%s»" % function["name"])
        for actual, formal in zip(actuals, formals):
            actual_type = _validate_configuration_expression(actual, parameters, functions, formal_arguments, depth + 1, allow_parameters, slots)
            if actual_type != _CONFIGURATION_TYPES[formal["type"]]:
                raise ValueError("Неверный тип аргумента «%s» функции «%s»" % (formal["label"], function["name"]))
        return function["return_type"]
    if set(expression) != {"op", "args"} or not isinstance(expression["op"], str) or not isinstance(expression["args"], list):
        raise ValueError("Укажите параметр, константу, аргумент или операцию")
    op, args = expression["op"], expression["args"]
    arities = {"and": (2, None), "or": (2, None), "min": (2, None), "max": (2, None),
               "not": (1, 1), "abs": (1, 1), "eq": (2, 2), "ne": (2, 2),
               "gt": (2, 2), "gte": (2, 2), "lt": (2, 2), "lte": (2, 2),
               "in": (2, 2), "add": (2, 2), "sub": (2, 2), "mul": (2, 2),
               "div": (2, 2), "if": (3, 3), "ratio_in_range": (4, 4)}
    if op not in arities or len(args) < arities[op][0] or (arities[op][1] is not None and len(args) > arities[op][1]):
        raise ValueError("Неизвестная операция или неверное количество аргументов")
    types = [_validate_configuration_expression(arg, parameters, functions, formal_arguments, depth + 1, allow_parameters, slots) for arg in args]
    if op in ("and", "or", "not"):
        if any(value != "boolean" for value in types):
            raise ValueError("Логические операции требуют логические аргументы")
        return "boolean"
    if op in ("eq", "ne"):
        if types[0] != types[1] or types[0] == "list":
            raise ValueError("Сравниваемые значения должны иметь одинаковый скалярный тип")
        return "boolean"
    if op in ("gt", "gte", "lt", "lte", "add", "sub", "mul", "div", "min", "max", "abs", "ratio_in_range"):
        if any(value != "number" for value in types):
            raise ValueError("Арифметические операции требуют числовые аргументы")
        return "boolean" if op in ("gt", "gte", "lt", "lte", "ratio_in_range") else "number"
    if op == "in":
        if types[1] != "list" or types[0] == "list":
            raise ValueError("Для операции «входит в» укажите список констант")
        list_value = args[1].get("const") if isinstance(args[1], dict) else None
        if not isinstance(list_value, list) or any(
            ("boolean" if isinstance(item, bool) else
             "number" if isinstance(item, (int, float)) else
             "text" if isinstance(item, str) else None) != types[0]
            for item in list_value
        ):
            raise ValueError("Значения списка должны совпадать по типу с проверяемым значением")
        return "boolean"
    if op == "if":
        if types[0] != "boolean" or types[1] != types[2]:
            raise ValueError("Для «если» нужны логическое условие и варианты одного типа")
        return types[1]
    raise ValueError("Неизвестная операция")


def _configuration_call_ids(expression):
    if isinstance(expression, list):
        for item in expression:
            yield from _configuration_call_ids(item)
    elif isinstance(expression, dict):
        if "call" in expression:
            try:
                yield int(expression["call"])
            except (TypeError, ValueError):
                return
        for value in expression.values():
            yield from _configuration_call_ids(value)


def _validate_configuration_function_graph(functions):
    dependencies = {
        function_id: set(_configuration_call_ids(function["expression"]))
        for function_id, function in functions.items()
    }
    visiting, visited = set(), set()

    def visit(function_id):
        if function_id in visiting:
            raise ValueError("Обнаружена циклическая зависимость пользовательских функций")
        if function_id in visited:
            return
        if function_id not in functions:
            raise ValueError("Функция ссылается на несуществующую функцию")
        visiting.add(function_id)
        for dependency in dependencies[function_id]:
            visit(dependency)
        visiting.remove(function_id)
        visited.add(function_id)

    for function_id in functions:
        visit(function_id)


def _configuration_parameter_types(product_id):
    template = ConfigurationTemplate.objects.filter(product_id=product_id).first()
    if template is None:
        raise ValueError("Сначала сохраните шаблон параметров изделия")
    return {item["key"]: item["type"] for item in template.parameters}


def _validate_configuration_arguments(arguments):
    if not isinstance(arguments, list):
        raise ValueError("Формальные аргументы должны быть списком")
    keys = set()
    for argument in arguments:
        if not isinstance(argument, dict):
            raise ValueError("Некорректное описание формального аргумента")
        key, label, kind = argument.get("key"), argument.get("label"), argument.get("type")
        if not isinstance(key, str) or not re.fullmatch(r"[A-Za-z_][A-Za-z0-9_]*", key) or key in keys:
            raise ValueError("Ключи аргументов должны быть уникальными и состоять из латиницы, цифр и _")
        if not isinstance(label, str) or not label.strip() or kind not in _CONFIGURATION_FUNCTION_TYPES:
            raise ValueError("Для аргумента укажите название и поддерживаемый тип")
        keys.add(key)


def _validate_configuration_function_body(expression, arguments, return_type, functions):
    if return_type not in {"boolean", "number", "text"}:
        raise ValueError("Неизвестный тип результата функции")
    formal_types = {argument["key"]: argument["type"] for argument in arguments}
    body_type = _validate_configuration_expression(expression, {}, functions, formal_types, allow_parameters=False)
    if body_type != _CONFIGURATION_TYPES[return_type]:
        raise ValueError("Тип выражения функции не совпадает с объявленным типом результата")


@require_http_methods(["POST"])
def api_save_configuration_template(request):
    try:
        payload = _parse_json(request)
        product_id = int(payload["product_id"])
        product = Product.objects.get(pk=product_id)
        if not product.product_type.can_have_bom:
            raise ValueError("Конфигуратор допустим только для изделий, у которых может быть состав (деталь, сборка, комплект, комплекс)")
        if ClassifierNode.objects.filter(parent_id=product.classifier_node_id).exists():
            raise ValueError("Конфигуратор создаётся только для изделия в терминальном классе")
        parameters = payload.get("parameters")
        slots = payload.get("slots")
        if parameters is None and slots is None:
            raise ValueError("Передайте параметры и/или слоты шаблона")
        if parameters is not None:
            if not isinstance(parameters, list):
                raise ValueError("Параметры должны быть списком")
            keys = set()
            for parameter in parameters:
                if not isinstance(parameter, dict) or not parameter.get("key") or not parameter.get("label"):
                    raise ValueError("У каждого параметра должны быть ключ и название")
                if parameter["key"] in keys:
                    raise ValueError("Ключи параметров должны быть уникальны")
                if parameter.get("type") not in ("number", "integer", "text", "enum", "boolean"):
                    raise ValueError("Неизвестный тип параметра")
                if parameter["type"] == "enum" and not isinstance(parameter.get("choices"), list):
                    raise ValueError("Для перечисления задайте список вариантов")
                if "required" in parameter and not isinstance(parameter["required"], bool):
                    raise ValueError("Признак обязательности параметра должен быть логическим")
                if "group" in parameter and (not isinstance(parameter["group"], str) or not parameter["group"].strip()):
                    raise ValueError("Группа параметра должна быть непустой строкой")
                keys.add(parameter["key"])
            ConfigurationTemplate.objects.update_or_create(product_id=product_id, defaults={"parameters": parameters})
        elif not ConfigurationTemplate.objects.filter(product_id=product_id).exists():
            raise ValueError("Сначала сохраните шаблон параметров изделия")
        if slots is not None:
            save_configuration_slots(product_id, slots)
        template = ConfigurationTemplate.objects.filter(product_id=product_id).first()
        return JsonResponse({"ok": True, "data": {
            "parameters": template.parameters if template else [],
            "slots": _configuration_slots_data(product_id),
        }})
    except (ValueError, TypeError, KeyError, Product.DoesNotExist, DatabaseError) as e:
        return _json_error(_db_message(e) if isinstance(e, DatabaseError) else str(e))


@require_http_methods(["GET", "POST"])
def api_configuration_rules(request):
    if request.method == "GET":
        product_id = request.GET.get("product_id")
        rules = ConfigurationRule.objects.filter(product_id=product_id).values("id", "name", "expression")
        return JsonResponse({"ok": True, "data": list(rules)})
    try:
        payload = _parse_json(request)
        product_id = int(payload["product_id"])
        Product.objects.get(pk=product_id)
        name, expression = payload["name"].strip(), payload["expression"]
        description = (payload.get("description") or "").strip()
        if not name or not isinstance(expression, dict):
            raise ValueError("Нужны название и JSON-выражение правила")
        result_type = _validate_configuration_expression(
            expression, _configuration_parameter_types(product_id), _configuration_function_map(),
            slots=_configuration_slots_map(product_id)
        )
        if result_type != "boolean":
            raise ValueError("Правило должно возвращать логическое значение")
        if ConfigurationRule.objects.filter(product_id=product_id, name__iexact=name).exists():
            raise ValueError("Правило с таким названием уже существует для этого изделия")
        rule = ConfigurationRule.objects.create(product_id=product_id, name=name, expression=expression, description=description)
        return JsonResponse({"ok": True, "data": {"id": rule.id, "name": rule.name, "expression": rule.expression, "description": rule.description}})
    except (ValueError, TypeError, AttributeError, KeyError, Product.DoesNotExist, DatabaseError) as e:
        return _json_error(_db_message(e) if isinstance(e, DatabaseError) else str(e))


@require_http_methods(["PUT", "DELETE"])
def api_configuration_rule_detail(request, rule_id):
    rule = ConfigurationRule.objects.filter(pk=rule_id).first()
    if rule is None:
        return _json_error("Правило не найдено", 404)
    if request.method == "DELETE":
        try:
            rule.delete()
        except DatabaseError as e:
            return _json_error(_db_message(e))
        return JsonResponse({"ok": True})

    try:
        payload = _parse_json(request)
        name = payload["name"].strip()
        expression = payload["expression"]
        description = (payload.get("description") or "").strip()
        if not name or not isinstance(expression, dict):
            raise ValueError("Нужны название и JSON-выражение правила")
        result_type = _validate_configuration_expression(
            expression, _configuration_parameter_types(rule.product_id), _configuration_function_map(),
            slots=_configuration_slots_map(rule.product_id)
        )
        if result_type != "boolean":
            raise ValueError("Правило должно возвращать логическое значение")
        if ConfigurationRule.objects.filter(product_id=rule.product_id, name__iexact=name).exclude(pk=rule_id).exists():
            raise ValueError("Правило с таким названием уже существует для этого изделия")
        rule.name = name
        rule.expression = expression
        rule.description = description
        rule.save(update_fields=["name", "expression", "description"])
        return JsonResponse({"ok": True, "data": {"id": rule.id, "name": rule.name, "expression": rule.expression, "description": rule.description}})
    except (ValueError, TypeError, AttributeError, KeyError, DatabaseError) as e:
        return _json_error(_db_message(e) if isinstance(e, DatabaseError) else str(e))


@require_http_methods(["GET", "POST"])
def api_configuration_functions(request):
    if request.method == "GET":
        functions = ConfigurationFunction.objects.order_by("id")
        return JsonResponse({"ok": True, "data": list(functions.values("id", "name", "arguments", "return_type", "expression"))})
    try:
        payload = _parse_json(request)
        functions = _configuration_function_map()
        name = payload["name"].strip()
        arguments, return_type, expression = payload["arguments"], payload["return_type"], payload["expression"]
        if not name or not isinstance(expression, dict):
            raise ValueError("Укажите название и выражение функции")
        if ConfigurationFunction.objects.filter(name__iexact=name).exists():
            raise ValueError("Функция с таким названием уже существует в библиотеке")
        _validate_configuration_arguments(arguments)
        _validate_configuration_function_body(expression, arguments, return_type, functions)
        function = ConfigurationFunction.objects.create(
            name=name, arguments=arguments, return_type=return_type, expression=expression
        )
        return JsonResponse({"ok": True, "data": {
            "id": function.id, "name": function.name, "arguments": function.arguments,
            "return_type": function.return_type, "expression": function.expression
        }})
    except (ValueError, TypeError, AttributeError, KeyError, DatabaseError) as e:
        return _json_error(_db_message(e) if isinstance(e, DatabaseError) else str(e))


@require_http_methods(["PUT", "DELETE"])
def api_configuration_function_detail(request, function_id):
    function = ConfigurationFunction.objects.filter(pk=function_id).first()
    if function is None:
        return _json_error("Функция не найдена", 404)
    if request.method == "DELETE":
        functions = _configuration_function_map()
        used_by_rules = any(
            function_id in set(_configuration_call_ids(rule["expression"]))
            for rule in ConfigurationRule.objects.values("expression")
        )
        used_by_functions = any(
            function_id in set(_configuration_call_ids(other["expression"]))
            for other_id, other in functions.items() if other_id != function_id
        )
        if used_by_rules or used_by_functions:
            return _json_error("Нельзя удалить функцию, пока она используется в правилах или других функциях")
        try:
            function.delete()
        except DatabaseError as e:
            return _json_error(_db_message(e))
        return JsonResponse({"ok": True})

    try:
        payload = _parse_json(request)
        name = payload["name"].strip()
        arguments, return_type, expression = payload["arguments"], payload["return_type"], payload["expression"]
        if not name or not isinstance(expression, dict):
            raise ValueError("Укажите название и выражение функции")
        if ConfigurationFunction.objects.filter(name__iexact=name).exclude(pk=function_id).exists():
            raise ValueError("Функция с таким названием уже существует в библиотеке")
        _validate_configuration_arguments(arguments)
        signature_used = (
            any(function_id in set(_configuration_call_ids(rule["expression"]))
                for rule in ConfigurationRule.objects.values("expression"))
        ) or any(
            function_id in set(_configuration_call_ids(other["expression"]))
            for other_id, other in _configuration_function_map().items()
            if other_id != function_id
        )
        if signature_used and (arguments != function.arguments or return_type != function.return_type):
            raise ValueError("Нельзя менять аргументы или тип результата функции, пока она используется")
        functions = _configuration_function_map()
        functions[function_id] = {
            "id": function_id, "name": name, "arguments": arguments,
            "return_type": return_type, "expression": expression
        }
        _validate_configuration_function_body(expression, arguments, return_type, functions)
        _validate_configuration_function_graph(functions)
        function.name, function.arguments = name, arguments
        function.return_type, function.expression = return_type, expression
        function.save(update_fields=["name", "arguments", "return_type", "expression"])
        return JsonResponse({"ok": True, "data": {
            "id": function.id, "name": function.name, "arguments": function.arguments,
            "return_type": function.return_type, "expression": function.expression
        }})
    except (ValueError, TypeError, AttributeError, KeyError, DatabaseError) as e:
        return _json_error(_db_message(e) if isinstance(e, DatabaseError) else str(e))


@require_http_methods(["POST"])
def api_check_configuration(request):
    try:
        payload = _parse_json(request)
        product_id, parameters = int(payload["product_id"]), payload["parameters"]
        components = payload.get("components") or {}
        with connection.cursor() as cursor:
            cursor.execute("SELECT check_configuration_report(%s, %s::jsonb, %s::jsonb)",
                           [product_id, json.dumps(parameters), json.dumps(components)])
            report = cursor.fetchone()[0]
        if isinstance(report, str):
            report = json.loads(report)
        return JsonResponse({"ok": True, "data": report})
    except (ValueError, KeyError, DatabaseError) as e:
        return _json_error(_db_message(e) if isinstance(e, DatabaseError) else str(e))


@require_http_methods(["GET", "POST"])
def api_create_configuration_variant(request):
    if request.method == "GET":
        try:
            product_id = int(request.GET["product_id"])
            Product.objects.get(pk=product_id)
        except KeyError:
            return _json_error("Укажите изделие")
        except ValueError:
            return _json_error("Некорректный идентификатор изделия")
        except Product.DoesNotExist:
            return _json_error("Изделие не найдено", 404)
        variants = ConfigurationVariant.objects.filter(product_id=product_id).order_by("-created_at", "-id")
        used_variant_ids = set(CustomerOrderLine.objects.filter(
            variant__product_id=product_id
        ).values_list("variant_id", flat=True))
        components_by_variant = {}
        for vc in (ConfigurationVariantComponent.objects.filter(variant__product_id=product_id)
                   .select_related("slot", "component").order_by("slot__position_no", "slot__id")):
            components_by_variant.setdefault(vc.variant_id, []).append({
                "slot_key": vc.slot.key, "slot_label": vc.slot.label,
                "component_id": vc.component_id, "component_name": vc.component.name,
                "quantity": float(vc.slot.quantity),
            })
        return JsonResponse({"ok": True, "data": [{
            "id": variant.id,
            "parameters": variant.parameters,
            "components": components_by_variant.get(variant.id, []),
            "created_at": variant.created_at.isoformat(),
            "used_in_order": variant.id in used_variant_ids,
        } for variant in variants]})

    try:
        payload = _parse_json(request)
        product_id, parameters = int(payload["product_id"]), payload["parameters"]
        components = payload.get("components") or {}
        with connection.cursor() as cursor:
            cursor.execute("SELECT create_variant(%s, %s::jsonb, %s::jsonb)",
                           [product_id, json.dumps(parameters), json.dumps(components)])
            variant_id = cursor.fetchone()[0]
        return JsonResponse({"ok": True, "data": {"id": variant_id}})
    except (ValueError, KeyError, DatabaseError) as e:
        return _json_error(_db_message(e) if isinstance(e, DatabaseError) else str(e))


@require_http_methods(["DELETE"])
def api_delete_configuration_variant(request, variant_id):
    try:
        variant = ConfigurationVariant.objects.filter(pk=variant_id).first()
        if variant is None:
            return _json_error("Вариант исполнения не найден", 404)
        if CustomerOrderLine.objects.filter(variant_id=variant_id).exists():
            return _json_error("Нельзя удалить вариант: он используется в заказе")
        variant.delete()
    except DatabaseError as e:
        return _json_error(_db_message(e))
    return JsonResponse({"ok": True})


"Список типовых изделий: сколько у каждого параметров, правил и созданных вариантов"
@require_http_methods(["GET"])
def api_configuration_templates(request):
    rule_counts = dict(ConfigurationRule.objects.values_list("product_id").annotate(n=Count("id")))
    variant_counts = dict(ConfigurationVariant.objects.values_list("product_id").annotate(n=Count("id")))
    templates = ConfigurationTemplate.objects.select_related("product").order_by("product__name")
    data = [{
        "product_id": t.product_id,
        "product_name": t.product.name,
        "designation": t.product.designation,
        "parameters_count": len(t.parameters) if isinstance(t.parameters, list) else 0,
        "rules_count": rule_counts.get(t.product_id, 0),
        "variants_count": variant_counts.get(t.product_id, 0),
    } for t in templates]
    return JsonResponse({"ok": True, "data": data})


"Удалить шаблон изделия вместе с его правилами (правила удаляет БД каскадом). Если по шаблону есть варианты — отказ"
@require_http_methods(["DELETE"])
def api_delete_configuration_template(request, product_id):
    template = ConfigurationTemplate.objects.filter(product_id=product_id).first()
    if template is None:
        return _json_error("Шаблон не найден", 404)
    variants = ConfigurationVariant.objects.filter(product_id=product_id).count()
    if variants:
        return _json_error("Нельзя удалить шаблон: по нему создано вариантов исполнения — %d" % variants)
    try:
        template.delete()
    except DatabaseError as e:
        return _json_error(_db_message(e))
    return JsonResponse({"ok": True})


"Спецификация сборки варианта: иерархический список выбранных компонентов и их состава"
@require_http_methods(["GET"])
def api_variant_bom(request, variant_id):
    variant = ConfigurationVariant.objects.filter(pk=variant_id).first()
    if variant is None:
        return _json_error("Вариант исполнения не найден", 404)
    with connection.cursor() as cursor:
        cursor.execute(
            "SELECT lvl, slot_key, slot_label, component_id, designation, name, "
            "       product_type_code, quantity, unit, path FROM variant_bom(%s)", [variant_id])
        columns = [c[0] for c in cursor.description]
        rows = [dict(zip(columns, row)) for row in cursor.fetchall()]
    for row in rows:
        if row["quantity"] is not None:
            row["quantity"] = float(row["quantity"])
    return JsonResponse({"ok": True, "data": {
        "variant_id": variant_id, "product_id": variant.product_id, "rows": rows}})


"Ведомость материалов варианта: сводное количество и стоимость каждого ресурса на партию"
@require_http_methods(["GET"])
def api_variant_materials(request, variant_id):
    variant = ConfigurationVariant.objects.filter(pk=variant_id).first()
    if variant is None:
        return _json_error("Вариант исполнения не найден", 404)
    try:
        quantity = float(request.GET.get("quantity", "1"))
        if not isfinite(quantity) or quantity <= 0:
            raise ValueError
    except (TypeError, ValueError):
        return _json_error("Количество должно быть положительным числом")
    with connection.cursor() as cursor:
        cursor.execute(
            "SELECT component_id, designation, name, classifier_node_id, class_name, "
            "       product_type_code, total_quantity, unit, total_cost FROM variant_materials(%s, %s)",
            [variant_id, quantity])
        columns = [c[0] for c in cursor.description]
        rows = [dict(zip(columns, row)) for row in cursor.fetchall()]
    for row in rows:
        row["total_quantity"] = float(row["total_quantity"]) if row["total_quantity"] is not None else None
        row["total_cost"] = float(row["total_cost"]) if row["total_cost"] is not None else None
    return JsonResponse({"ok": True, "data": {
        "variant_id": variant_id, "quantity": quantity, "rows": rows}})


"Библиотека правил по умолчанию: базовые правила совместимости для привязки к шаблонам"
@require_http_methods(["GET", "POST"])
def api_configuration_default_rules(request):
    if request.method == "GET":
        return JsonResponse({"ok": True, "data": list(
            ConfigurationDefaultRule.objects.order_by("id").values("id", "name", "expression", "description"))})
    try:
        payload = _parse_json(request)
        name = payload["name"].strip()
        expression = payload["expression"]
        description = (payload.get("description") or "").strip()
        if not name or not isinstance(expression, dict):
            raise ValueError("Укажите название и JSON-выражение правила")
        if ConfigurationDefaultRule.objects.filter(name__iexact=name).exists():
            raise ValueError("Правило с таким названием уже есть в библиотеке")
        rule = ConfigurationDefaultRule.objects.create(name=name, expression=expression, description=description)
        return JsonResponse({"ok": True, "data": {
            "id": rule.id, "name": rule.name, "expression": rule.expression, "description": rule.description}})
    except (ValueError, TypeError, AttributeError, KeyError, DatabaseError) as e:
        return _json_error(_db_message(e) if isinstance(e, DatabaseError) else str(e))


@require_http_methods(["DELETE"])
def api_configuration_default_rule_detail(request, rule_id):
    rule = ConfigurationDefaultRule.objects.filter(pk=rule_id).first()
    if rule is None:
        return _json_error("Правило не найдено", 404)
    rule.delete()
    return JsonResponse({"ok": True})


def _rule_slot_keys(expression):
    """Слоты, на которые ссылается правило, и параметры, по которым можно определить класс слота."""
    result = {}
    def walk(node):
        if isinstance(node, dict):
            slot_param = node.get("slot_param")
            if isinstance(slot_param, dict) and slot_param.get("slot") and slot_param.get("param_id") is not None:
                result.setdefault(str(slot_param["slot"]), set()).add(int(slot_param["param_id"]))
            for value in node.values():
                walk(value)
        elif isinstance(node, list):
            for value in node:
                walk(value)
    walk(expression)
    return result


def _ensure_rule_slots(product_id, defaults):
    """Создаёт недостающие слоты, определяя их класс по параметрам из правил."""
    existing = set(ConfigurationSlot.objects.filter(product_id=product_id).values_list("key", flat=True))
    position = ConfigurationSlot.objects.filter(product_id=product_id).count()
    created = []
    for default in defaults:
        for key, param_ids in _rule_slot_keys(default.expression).items():
            if key in existing:
                continue
            node_ids = set(ParameterDefinition.objects.filter(id__in=param_ids)
                           .values_list("classifier_node_id", flat=True))
            if len(node_ids) != 1:
                raise ValueError("Нельзя автоматически создать слот «%s»: правило ссылается на параметры разных классов" % key)
            node = ClassifierNode.objects.get(id=node_ids.pop())
            ConfigurationSlot.objects.create(
                product_id=product_id, key=key, label=node.name,
                classifier_node_id=node.id, is_required=True, quantity=1, position_no=position)
            position += 1
            existing.add(key)
            created.append({"key": key, "label": node.name})
    return created


"Привязка правил по умолчанию к шаблону: копирование с проверкой на параметры и слоты изделия"
@require_http_methods(["POST"])
def api_apply_default_rules(request):
    try:
        payload = _parse_json(request)
        product_id = int(payload["product_id"])
        rule_ids = payload.get("rule_ids")
        defaults = list(ConfigurationDefaultRule.objects.order_by("id"))
        if rule_ids is not None:
            selected = {int(rule_id) for rule_id in rule_ids}
            defaults = [rule for rule in defaults if rule.id in selected]
        created = []
        created_slots = []
        with transaction.atomic():
            # Пустому изделию шаблон и недостающие слоты создаются сразу по правилам библиотеки.
            if defaults:
                ConfigurationTemplate.objects.get_or_create(product_id=product_id, defaults={"parameters": []})
                created_slots = _ensure_rule_slots(product_id, defaults)
            parameter_types = _configuration_parameter_types(product_id)
            functions = _configuration_function_map()
            slots = _configuration_slots_map(product_id)
            for default in defaults:
                if ConfigurationRule.objects.filter(product_id=product_id, name__iexact=default.name).exists():
                    continue
                try:
                    result_type = _validate_configuration_expression(
                        default.expression, parameter_types, functions, slots=slots)
                    if result_type != "boolean":
                        raise ValueError("правило должно возвращать логическое значение")
                except ValueError as e:
                    raise ValueError("Правило «%s» не подходит шаблону: %s" % (default.name, e))
                rule = ConfigurationRule.objects.create(
                    product_id=product_id, name=default.name,
                    expression=default.expression, description=default.description)
                created.append({"id": rule.id, "name": rule.name})
        return JsonResponse({"ok": True, "data": {"created": created, "created_slots": created_slots}})
    except (ValueError, TypeError, KeyError, DatabaseError) as e:
        return _json_error(_db_message(e) if isinstance(e, DatabaseError) else str(e))


def _orders_for_user(request):
    orders = CustomerOrder.objects.all()
    if not getattr(getattr(request, "user", None), "is_superuser", False):
        orders = orders.filter(user_id=getattr(request.user, "id", None))
    return orders


def _order_for_user(request, order_id):
    return get_object_or_404(_orders_for_user(request), pk=order_id)


@require_http_methods(["GET"])
def api_orders(request):
    return JsonResponse({"ok": True, "data": [_order_data(order) for order in _orders_for_user(request).order_by("-created_at")]})


@require_http_methods(["GET"])
def api_next_order_number(request):
    try:
        return JsonResponse({"ok": True, "data": {"number": _next_order_number()}})
    except DatabaseError as e:
        return _json_error(_db_message(e))


@require_http_methods(["POST"])
def api_create_order(request):
    try:
        payload = _parse_json(request)
        contact_info = _validate_order_contact(payload.get("contact_info", ""))
        organization = (payload.get("organization") or "").strip()
        contact = (payload.get("contact") or "").strip()
        if not organization:
            raise ValueError("Укажите организацию")
        if not contact:
            raise ValueError("Укажите контактное лицо")
        due_date = _order_date(payload.get("due_date"))
        with transaction.atomic():
            number = _next_order_number()
            order = CustomerOrder.objects.create(number=number, organization=organization,
                contact=contact, contact_info=contact_info,
                due_date=due_date, user_id=getattr(request.user, "id", None))
        return JsonResponse({"ok": True, "data": _order_data(order, True)})
    except (ValueError, KeyError, DatabaseError) as e:
        return _json_error(_db_message(e) if isinstance(e, DatabaseError) else str(e))


@require_http_methods(["GET", "PUT", "DELETE"])
def api_order_detail(request, order_id):
    order = _order_for_user(request, order_id)
    if request.method == "GET":
        return JsonResponse({"ok": True, "data": _order_data(order, True)})
    if request.method == "DELETE":
        try:
            _ensure_order_editable(order, request)
            order.delete()
            return JsonResponse({"ok": True})
        except (ValueError, DatabaseError) as e:
            return _json_error(_db_message(e) if isinstance(e, DatabaseError) else str(e))
    try:
        _ensure_order_editable(order, request)
        payload = _parse_json(request)
        if "organization" in payload:
            organization = payload["organization"].strip()
            if not organization:
                raise ValueError("Укажите организацию")
            order.organization = organization
        if "contact" in payload:
            contact = payload["contact"].strip()
            if not contact:
                raise ValueError("Укажите контактное лицо")
            order.contact = contact
        if "due_date" in payload:
            order.due_date = _order_date(payload["due_date"])
        if "contact_info" in payload:
            setattr(order, "contact_info", _validate_order_contact(payload["contact_info"]))
        order.save()
        return JsonResponse({"ok": True, "data": _order_data(order, True)})
    except (ValueError, DatabaseError) as e:
        return _json_error(_db_message(e) if isinstance(e, DatabaseError) else str(e))


"Подтвердить заказ: перевести в процесс; дальнейшие изменения — только администратору"
@require_http_methods(["POST"])
def api_confirm_order(request, order_id):
    order = _order_for_user(request, order_id)
    try:
        if getattr(order, "status", "new") == "in_progress":
            raise ValueError("Заказ уже подтверждён")
        order.status = "in_progress"
        order.save(update_fields=["status"])
        return JsonResponse({"ok": True, "data": _order_data(order, True)})
    except (ValueError, DatabaseError) as e:
        return _json_error(_db_message(e) if isinstance(e, DatabaseError) else str(e))


@require_http_methods(["POST"])
def api_order_lines(request, order_id):
    order = _order_for_user(request, order_id)
    try:
        payload = _parse_json(request)
        _ensure_order_editable(order, request)
        product_id = int(payload["product_id"])
        product = Product.objects.get(pk=product_id)
        quantity = _order_quantity(payload["quantity"])
        variant_id = payload.get("variant_id") or None
        template_exists = ConfigurationTemplate.objects.filter(product_id=product_id).exists()
        if template_exists:
            if not variant_id:
                raise ValueError("Для типового изделия выберите вариант исполнения или создайте новый")
            if not ConfigurationVariant.objects.filter(id=variant_id, product_id=product_id).exists():
                raise ValueError("Выбранный вариант исполнения не принадлежит этому изделию")
        elif variant_id:
            raise ValueError("Для изделия без конфигуратора нельзя указать вариант исполнения")
        line = CustomerOrderLine.objects.create(order=order, product=product, variant_id=variant_id, quantity=quantity)
        return JsonResponse({"ok": True, "data": _order_line_data(line)})
    except (ValueError, KeyError, CustomerOrder.DoesNotExist, Product.DoesNotExist, DatabaseError) as e:
        return _json_error(_db_message(e) if isinstance(e, DatabaseError) else str(e))


@require_http_methods(["PUT", "DELETE"])
def api_order_line_detail(request, line_id):
    line_query = CustomerOrderLine.objects.select_related("order", "product", "variant")
    if not getattr(getattr(request, "user", None), "is_superuser", False):
        line_query = line_query.filter(order__user_id=getattr(request.user, "id", None))
    line = get_object_or_404(line_query, pk=line_id)
    try:
        _ensure_order_editable(line.order, request)
        if request.method == "DELETE":
            line.delete()
            return JsonResponse({"ok": True})
        payload = _parse_json(request)
        if "quantity" in payload:
            line.quantity = _order_quantity(payload["quantity"])
        if "variant_id" in payload:
            raw_variant_id = payload.get("variant_id")
            try:
                variant_id = int(raw_variant_id) if raw_variant_id not in (None, "") else None
            except (TypeError, ValueError) as exc:
                raise ValueError("Некорректный вариант исполнения") from exc
            template_exists = ConfigurationTemplate.objects.filter(product_id=line.product_id).exists()
            if template_exists:
                if not variant_id:
                    raise ValueError("Для типового изделия выберите вариант исполнения")
                if not ConfigurationVariant.objects.filter(id=variant_id, product_id=line.product_id).exists():
                    raise ValueError("Выбранный вариант исполнения не принадлежит этому изделию")
            elif variant_id:
                raise ValueError("Для изделия без конфигуратора нельзя указать вариант исполнения")
            line.variant_id = variant_id
        line.save()
        return JsonResponse({"ok": True, "data": _order_line_data(line)})
    except (ValueError, DatabaseError) as e:
        return _json_error(_db_message(e) if isinstance(e, DatabaseError) else str(e))


def _serialize_product(product):
    return {
        "id": product.id,
        "name": product.name,
        "sku": product.sku,
        "price": product.price,
        "supplier": product.supplier,
        "weight_gram": product.weight_gram,
        "classifier_node_id": product.classifier_node_id,
        "designation": product.designation,
        "product_type": product.product_type_id,
        "unit_id": product.unit_id,
        "base_product_id": product.base_product_id,
        "base_product_name": product.base_product.name if product.base_product_id and product.base_product else None,
    }


def _serialize_enum_definition(ed):
    return {
        "id": ed.id,
        "classifier_node_id": ed.classifier_node_id,
        "description": ed.description,
    }

def _serialize_enum_value(ev):
    return {
        "id": ev.id,
        "enum_definition_id": ev.enum_definition_id,
        "value_str": ev.value_str,
        "value_int": ev.value_int,
        "value_real": ev.value_real,
        "sort_order": ev.sort_order,
    }

def _serialize_product_attribute_value(pav):
    return {
        "id": pav.id,
        "product_id": pav.product_id,
        "enum_value_id": pav.enum_value_id,
    }

def _serialize_unit_dimension(ud):
    return {"id": ud.id, "name": ud.name}

def _serialize_unit(u):
    return {
        "id": u.id,
        "dimension_id": u.dimension_id,
        "dimension_name": u.dimension.name if hasattr(u, 'dimension') and u.dimension else None,
        "name": u.name,
        "symbol": u.symbol,
        "to_base_factor": float(u.to_base_factor) if u.to_base_factor else None,
        "to_base_offset": float(u.to_base_offset) if u.to_base_offset else None,
    }

def _serialize_parameter_definition(pd):
    result = {
        "id": pd.id,
        "classifier_node_id": pd.classifier_node_id,
        "name": pd.name,
        "unit_id": pd.unit_id,
        "unit_symbol": pd.unit.symbol if pd.unit else None,
        "value_type": pd.value_type,
        "sort_order": pd.sort_order,
        "is_required": pd.is_required,
        "param_group": pd.param_group,
        "overrides_id": pd.overrides_id,
    }
    if pd.value_type in ("int", "real"):
        constraint = ParameterNumericConstraint.objects.filter(
            parameter_definition_id=pd.id
        ).first()
        result["min_value"] = float(constraint.min_value) if constraint else 0
        result["max_value"] = float(constraint.max_value) if constraint else None
    if pd.value_type == "enum":
        with connection.cursor() as cursor:
            cursor.execute(
                "WITH RECURSIVE anc AS ("
                "  SELECT id, parent_id, 0 AS d FROM classifier_node WHERE id = %s"
                "  UNION ALL"
                "  SELECT cn.id, cn.parent_id, anc.d + 1 FROM classifier_node cn JOIN anc ON cn.id = anc.parent_id"
                ") SELECT ed.id FROM anc JOIN enum_definition ed ON ed.classifier_node_id = anc.id "
                "ORDER BY anc.d LIMIT 1",
                [pd.classifier_node_id],
            )
            row = cursor.fetchone()
            enum_definition = EnumDefinition.objects.filter(id=row[0]).first() if row else None
            cursor.execute(
                "SELECT enum_value_id FROM parameter_enum_allowed WHERE parameter_definition_id = %s",
                [pd.id],
            )
            result["allowed_enum_value_ids"] = [r[0] for r in cursor.fetchall()]
            cursor.execute("SELECT effective_enum_allowed(%s)", [pd.id])
            result["effective_enum_value_ids"] = cursor.fetchone()[0] or []
            result["parent_enum_value_ids"] = []
            if pd.overrides_id:
                cursor.execute("SELECT effective_enum_allowed(%s)", [pd.overrides_id])
                result["parent_enum_value_ids"] = cursor.fetchone()[0] or []
        result["enum_values"] = [
            _serialize_enum_value(value)
            for value in EnumValue.objects.filter(
                enum_definition=enum_definition
            ).order_by("sort_order", "id")
        ] if enum_definition else []
    elif pd.value_type == "str":
        result["allowed_values"] = [
            value for value in ProductParameterValue.objects.filter(
                parameter_definition_id=pd.id,
                value_str__isnull=False,
            ).values_list("value_str", flat=True).distinct().order_by("value_str")
            if value
        ]
    return result

def _serialize_product_parameter_value(ppv):
    return {
        "id": ppv.id,
        "product_id": ppv.product_id,
        "parameter_definition_id": ppv.parameter_definition_id,
        "value_str": ppv.value_str,
        "value_int": ppv.value_int,
        "value_real": float(ppv.value_real) if ppv.value_real is not None else None,
        "value_enum_id": ppv.value_enum_id,
    }

"Построение дерева категорий (classifier_node) с учетом уровня вложенности (level для древовидного вывода)"
@require_http_methods(["GET"])
def api_tree(request):
    nodes = build_tree_with_levels(base_output())
    data = [
        {
            "id": n.id,
            "name": n.name,
            "parent_id": n.parent_id,
            "level": getattr(n, "level", 0),
            "unit": n.unit,
            "sort_order": n.sort_order,
            "base_unit_id": n.base_unit_id,
        }
        for n in nodes
    ]
    return JsonResponse({"ok": True, "data": data})

"Получение продуктов для выбранной категории (и всех подкатегорий) по её id"
@require_http_methods(["GET"])
def api_category_products(request, category_id):
    all_categories = base_output()
    all_products = base_product_output()

    selected_category = get_object_or_404(ClassifierNode, id=category_id)
    _, products = display_parent_product(all_categories, all_products, category_id)

    return JsonResponse(
        {
            "ok": True,
            "data": {
                "category": {
                    "id": selected_category.id,
                    "name": selected_category.name,
                    "parent_id": selected_category.parent_id,
                },
                "products": [_serialize_product(p) for p in products],
            },
        }
    )

"Получение всех дочерних (потомков) для данной категории (classifier_node.id)"
@require_http_methods(["GET"])
def api_get_children(request, category_id):
    all_cats = base_output()
    category = get_object_or_404(ClassifierNode, id=category_id)
    descendants = search_child_nodes(all_cats, category_id)
    return JsonResponse({"ok": True, "data": {
        "category": {"id": category.id, "name": category.name, "parent_id": category.parent_id},
        "children": [{"id": c.id, "name": c.name, "parent_id": c.parent_id} for c in descendants]
    }})

"Получение родителей для заданной категории (classifier_node.id)"
@require_http_methods(["GET"])
def api_get_parents(request, category_id):
    all_cats = base_output()
    category = get_object_or_404(ClassifierNode, id=category_id)
    parents = search_parent_nodes(all_cats, category_id)
    return JsonResponse({"ok": True, "data": {
        "category": {"id": category.id, "name": category.name, "parent_id": category.parent_id},
        "parents": [{"id": p.id, "name": p.name, "parent_id": p.parent_id} for p in parents]
    }})

"Получение всех терминальных узлов в поддереве выбранной категории"
@require_http_methods(["GET"])
def api_get_terminals(request, category_id):
    all_cats = base_output()
    category = get_object_or_404(ClassifierNode, id=category_id)
    descendants = search_child_nodes(all_cats, category_id)
    descendants.append(category)
    terminal_nodes = [n for n in descendants if not has_children(all_cats, n.id)]
    return JsonResponse({"ok": True, "data": {
        "category": {"id": category.id, "name": category.name, "parent_id": category.parent_id},
        "terminal_nodes": [{"id": n.id, "name": n.name, "parent_id": n.parent_id} for n in terminal_nodes]
    }})

"Добавление новой категории (classifier_node) — имя обязательно, к терминальному узлу добавить нельзя"
@require_http_methods(["POST"])
def api_add_category(request):
    try:
        payload = _parse_json(request)
        name = (payload.get("name") or "").strip()
        if not name:
            return _json_error("Название категории обязательно")

        parent_id = payload.get("parent_id")
        parent_id = None if parent_id in ("", None) else int(parent_id)
        unit = payload.get("unit")
        base_unit_id = payload.get("base_unit_id")
        base_unit_id = None if base_unit_id in ("", None) else int(base_unit_id)

        category = add_category(name, parent_id, unit, base_unit_id)
        return JsonResponse(
            {
                "ok": True,
                "data": {
                    "id": category.id,
                    "name": category.name,
                    "parent_id": category.parent_id,
                    "unit": category.unit,
                    "base_unit_id": category.base_unit_id,
                },
            }
        )
    except ValueError as e:
        return _json_error(str(e))


@require_http_methods(["POST"])
def api_import_classifier(request):
    """Импорт классификатора и изделий из внешней системы (extend-прецедент)."""
    try:
        return JsonResponse({"ok": True, "data": import_classifier(_parse_json(request))})
    except (ValueError, TypeError) as e:
        return _json_error(str(e))
    except DatabaseError as e:
        return _json_error(_db_message(e))


"Добавление нового продукта (product) в категорию. Нельзя добавить к нетерминальному узлу"
@require_http_methods(["POST"])
def api_add_product(request):
    try:
        payload = _parse_json(request)
        name = (payload.get("name") or "").strip()
        if not name:
            return _json_error("Название товара обязательно")

        category_id = payload.get("parent_id")
        if category_id in ("", None):
            return _json_error("Для товара нужно выбрать родительскую категорию")

        product = add_product(
            name=name,
            category_id=int(category_id),
            sku=(payload.get("sku") or "").strip() or None,
            price=int(payload.get("price")),
            supplier=(payload.get("supplier") or "").strip(),
            weight_gram=int(payload.get("weight_gram")),
            designation=payload.get("designation"),
            product_type_code=payload.get("product_type") or "part",
            unit_id=payload.get("unit_id"),
        )
        return JsonResponse({"ok": True, "data": _serialize_product(product)})
    except (TypeError, ValueError) as e:
        return _json_error(str(e))


@csrf_exempt
@require_http_methods(["PUT"])
def api_update_product(request):
    try:
        payload = _parse_json(request)
        product = Product.objects.filter(id=int(payload.get("product_id"))).first()
        if product is None:
            return _json_error("Изделие не найдено", 404)
        for field in ("name", "sku", "supplier", "designation"):
            if field in payload:
                value = payload[field]
                setattr(product, field, (value or "").strip() or None if field != "name" else (value or "").strip())
        for field in ("price", "weight_gram"):
            if field in payload:
                setattr(product, field, int(payload[field]))
        if "product_type" in payload:
            product.product_type_id = payload["product_type"]
        if "unit_id" in payload:
            product.unit_id = payload["unit_id"] or None
        product.save()
        return JsonResponse({"ok": True, "data": _serialize_product(product)})
    except DatabaseError as e:
        return _json_error(_db_message(e))
    except (TypeError, ValueError) as e:
        return _json_error(str(e))

"Перемещение категории (classifier_node) к другому родителю. Запрещено перемещать в терминальную категорию с товарами или делать цикл"
@require_http_methods(["PUT"])
def api_move_category(request):
    try:
        payload = _parse_json(request)
        category_id = int(payload.get("category_id"))
        new_parent_id = payload.get("new_parent_id")
        new_parent_id = None if new_parent_id in ("", None) else int(new_parent_id)
        if Product.objects.filter(classifier_node_id=new_parent_id).exists():
            raise ValueError("Нельзя переместить категорию в терминальный узел, содержащий товары")

        move_category(category_id, new_parent_id)
        return JsonResponse({"ok": True, "message": "Категория перемещена"})
    except ValueError as e:
        return _json_error(str(e))

"Изменение порядка расстановки категорий (classifier_node) среди братьев на одном уровне"
@require_http_methods(["PUT"])
def api_reorder_category(request):
    try:
        payload = _parse_json(request)
        category_id = int(payload.get("category_id"))
        target_position_id = payload.get("target_position_id")
        target_position_id = None if target_position_id in ("", None) else int(target_position_id)

        reorder_category(category_id, target_position_id)
        return JsonResponse({"ok": True, "message": "Порядок обновлен"})
    except ValueError as e:
        return _json_error(str(e))

"""Получить дополнительную мета-информацию для интерфейса выбора новой родительской категории при перемещении
    Возвращает, можно ли переместить в ту или иную вершину, и причину блокировки (например, 'cycle', 'terminal')
"""
@require_http_methods(["GET"])
def api_nodes_move_metadata(request):
    moving_node_id = request.GET.get("node_id")
    if not moving_node_id:
        return _json_error("node_id required")

    all_base = base_output()
    all_products = base_product_output()
    moving_node_id = int(moving_node_id)

    child_ids = {child.id for child in search_child_nodes(all_base, moving_node_id)} | {moving_node_id}
    terminal_ids = {p.classifier_node_id for p in all_products}

    result = []
    for node in build_tree_with_levels(all_base):
        reason = None
        if node.id in child_ids:
            reason = "cycle"
        elif node.id in terminal_ids:
            reason = "terminal"

        result.append({
            "id": node.id,
            "name": node.name,
            "level": node.level,  # type: ignore
            "disabled": reason is not None,
            "reason": reason
        })

    return JsonResponse({"nodes": result})

"Получение информации о категории (classifier_node) и всех её потомках"
@require_http_methods(["GET"])
def api_category(request, category_id):
    category_id = int(category_id)
    category = get_object_or_404(ClassifierNode, id=category_id)

    # Получаем информацию о категории
    category_data = {
        "id": category.id,
        "name": category.name,
        "parent_id": category.parent_id,
        "unit": category.unit,
        "sort_order": category.sort_order,
    }

    descendants = search_child_nodes(base_output(), category_id)
    descendants_data = [
        {
            "id": d.id,
            "name": d.name,
            "parent_id": d.parent_id,
        }
        for d in descendants
    ]

    return JsonResponse({
        "ok": True,
        "data": {
            "category": category_data,
            "descendants": descendants_data
        }
    })

"Получение списка всех категорий (classifier_node)"
@require_http_methods(["GET"])
def api_categories(request):
    all_base = base_output()
    data = [
        {
            "id": node.id,
            "name": node.name,
            "parent_id": node.parent_id,
            "unit": node.unit,
            "sort_order": node.sort_order,
        }
        for node in all_base
    ]
    return JsonResponse({"ok": True, "data": data})

"Получение списка всех товаров (product)"
@require_http_methods(["GET"])
def api_products(request):
    all_products = base_product_output()
    data = [_serialize_product(product) for product in all_products]
    return JsonResponse({"ok": True, "data": data})

"Получение подробной информации по отдельному товару (product) по id"
@require_http_methods(["GET"])
def api_product(request, product_id):
    product_id = int(product_id)
    product = get_object_or_404(Product, id=product_id)
    data = _serialize_product(product)
    return JsonResponse({"ok": True, "data": data})

"Удаление категории (classifier_node) по id (с проверкой, что в ней нет товаров и терминалов с товарами)"
@require_http_methods(["DELETE"])
def api_delete_category(request):
    try:
        payload = _parse_json(request)
        category_id = int(payload.get("delete_id"))
        search_delete_category(category_id)
        return JsonResponse({"ok": True})
    except (ValueError, KeyError) as e:
        return _json_error(str(e))

"Удаление товара (product) по id"
@require_http_methods(["DELETE"])
def api_delete_product(request):
    try:
        payload = _parse_json(request)
        product_id = int(payload.get("delete_id"))
        search_delete_product(product_id)
        return JsonResponse({"ok": True})
    except (ValueError, KeyError) as e:
        return _json_error(str(e))

########################################################################################################################
"для перечислений"
########################################################################################################################
"Получить описание перечисления (enum_definition) и все значения (enum_value) для него"
@require_http_methods(["GET"])
def api_enum_definition(request, enum_definition_id):
    try:
        ed, values = get_enum_definition_with_values(enum_definition_id)
        return JsonResponse({
            "ok": True,
            "data": {
                "enum_definition": _serialize_enum_definition(ed),
                "values": [_serialize_enum_value(v) for v in values],
            }
        })
    except ValueError as e:
        return _json_error(str(e))

"Получить все перечисления (enum_definition) с их значениями (enum_value)"
@require_http_methods(["GET"])
def api_enums_all(request):
    # возвращаем все enum_definition с их values
    result = get_all_enums_with_values()
    data = []
    for item in result:
        ed = item["enum_definition"]
        vals = item["values"]
        data.append({
            "enum_definition": _serialize_enum_definition(ed),
            "values": [_serialize_enum_value(v) for v in vals],
        })
    return JsonResponse({"ok": True, "data": data})

"Получить все перечисления (enum_definition), определённые для категории и её потомков"
@require_http_methods(["GET"])
def api_enums_for_class_tree(request, classifier_node_id):
    try:
        enum_defs = enum_definitions_for_class_tree(classifier_node_id)
        return JsonResponse({
            "ok": True,
            "data": [{
                "id": ed.id,
                "classifier_node_id": ed.classifier_node_id,
                "description": ed.description,
                "values": [
                    _serialize_enum_value(value)
                    for value in EnumValue.objects.filter(
                        enum_definition_id=ed.id
                    ).order_by("sort_order", "id")
                ],
            } for ed in enum_defs]
        })
    except ValueError as e:
        return _json_error(str(e))

"Создание нового перечисления (enum_definition) для категории (classifier_node)"
@csrf_exempt
@require_http_methods(["POST"])
def api_create_enum_definition(request):
    try:
        payload = _parse_json(request)
        classifier_node_id = payload.get("classifier_node_id")
        description = payload.get("description")

        if classifier_node_id in (None, ""):
            return _json_error("classifier_node_id обязателен")

        ed = create_enum_definition(int(classifier_node_id), description)
        return JsonResponse({"ok": True, "data": _serialize_enum_definition(ed)})
    except (TypeError, ValueError) as e:
        return _json_error(str(e))

@csrf_exempt
@require_http_methods(["PUT"])
def api_update_enum_definition(request):
    try:
        payload = _parse_json(request)
        enum_definition_id = payload.get("enum_definition_id")
        description = (payload.get("description") or "").strip()
        if enum_definition_id in (None, "") or not description:
            return _json_error("enum_definition_id и description обязательны")
        enum_definition = EnumDefinition.objects.get(id=int(enum_definition_id))
        duplicate = EnumDefinition.objects.filter(
            description__iexact=description
        ).exclude(id=enum_definition.id).exists()
        if duplicate:
            return _json_error("Такое перечисление уже существует")
        enum_definition.description = description
        enum_definition.save(update_fields=["description"])
        return JsonResponse({"ok": True, "data": _serialize_enum_definition(enum_definition)})
    except EnumDefinition.DoesNotExist:
        return _json_error("Перечисление не найдено", 404)
    except (TypeError, ValueError) as e:
        return _json_error(str(e))

"Добавление нового значения перечисления (enum_value) в выбранное перечисление (enum_definition)"
@csrf_exempt
@require_http_methods(["POST"])
def api_add_enum_value(request):
    try:
        payload = _parse_json(request)
        enum_definition_id = payload.get("enum_definition_id")
        value_str = payload.get("value_str")
        value_int = payload.get("value_int")
        value_real = payload.get("value_real")

        if enum_definition_id in (None, ""):
            return _json_error("enum_definition_id обязателен")

        if value_int in ("", None):
            value_int = None
        else:
            value_int = int(value_int)

        if value_real in ("", None):
            value_real = None
        else:
            value_real = float(value_real)

        ev = add_enum_value(
            int(enum_definition_id),
            value_str=value_str,
            value_int=value_int,
            value_real=value_real,
        )
        return JsonResponse({"ok": True, "data": _serialize_enum_value(ev)})
    except (TypeError, ValueError) as e:
        return _json_error(str(e))

"Удалить значение перечисления (enum_value) по его id"
@csrf_exempt
@require_http_methods(["DELETE"])
def api_delete_enum_value(request):
    try:
        payload = _parse_json(request)
        enum_value_id = payload.get("enum_value_id")
        if enum_value_id in (None, ""):
            return _json_error("enum_value_id обязателен")

        delete_enum_value(int(enum_value_id))
        return JsonResponse({"ok": True, "data": {"deleted": int(enum_value_id)}})
    except (TypeError, ValueError) as e:
        return _json_error(str(e))


@csrf_exempt
@require_http_methods(["PUT"])
def api_update_enum_value(request):
    try:
        payload = _parse_json(request)
        value_int = payload.get("value_int")
        value_real = payload.get("value_real")
        ev = update_enum_value(
            payload.get("enum_value_id"),
            payload.get("value_str"),
            None if value_int in ("", None) else int(value_int),
            None if value_real in ("", None) else float(value_real),
        )
        return JsonResponse({"ok": True, "data": _serialize_enum_value(ev)})
    except (TypeError, ValueError) as e:
        return _json_error(str(e))

"Удалить перечисление (enum_definition), если оно пустое (нет ни одного enum_value)"
@csrf_exempt
@require_http_methods(["DELETE"])
def api_delete_enum_definition(request):
    try:
        payload = _parse_json(request)
        enum_definition_id = payload.get("enum_definition_id")
        if enum_definition_id in (None, ""):
            return _json_error("enum_definition_id обязателен")

        delete_enum_definition(int(enum_definition_id))
        return JsonResponse({"ok": True, "data": {"deleted": int(enum_definition_id)}})
    except (TypeError, ValueError) as e:
        return _json_error(str(e))

"Изменить порядок enum_value внутри одного перечисления (enum_definition)"
@csrf_exempt
@require_http_methods(["PUT"])
def api_reorder_enum_value(request):
    try:
        payload = _parse_json(request)
        enum_value_id = payload.get("enum_value_id")
        target_position_id = payload.get("target_position_id")

        if enum_value_id in (None, ""):
            return _json_error("enum_value_id обязателен")

        if target_position_id in ("", None):
            target_position_id = None
        else:
            target_position_id = int(target_position_id)

        reorder_enum_value(int(enum_value_id), target_position_id)
        return JsonResponse({"ok": True, "message": "Порядок enum_value обновлен"})
    except (TypeError, ValueError, EnumValue.DoesNotExist) as e:
        return _json_error(str(e))

"Назначить значение перечисления (enum_value) товару (product)"
@csrf_exempt
@require_http_methods(["POST"])
def api_assign_enum_value_to_product(request):
    try:
        payload = _parse_json(request)
        product_id = payload.get("product_id")
        enum_value_id = payload.get("enum_value_id")

        if product_id in (None, ""):
            return _json_error("product_id обязателен")

        if enum_value_id in ("", None):
            enum_value_id = None
        else:
            enum_value_id = int(enum_value_id)

        pav = assign_enum_value_to_product(int(product_id), enum_value_id)
        return JsonResponse({"ok": True, "data": _serialize_product_attribute_value(pav)})
    except (TypeError, ValueError) as e:
        return _json_error(str(e))

"Получить все product_attribute_value (атрибуты товаров, отношение товар/значение enum)"
@require_http_methods(["GET"])
def api_product_attribute_values(request):
    pavs = product_attribute_values_output()
    return JsonResponse({
        "ok": True,
        "data": [_serialize_product_attribute_value(p) for p in pavs]
    })

"Получить все характеристики-атрибуты для товара (product) по его id"
@require_http_methods(["GET"])
def api_product_enums(request, product_id):
    try:
        product = Product.objects.get(id=product_id)
    except Product.DoesNotExist:
        return JsonResponse({"ok": False, "error": "Product not found"}, status=404)

    enums = get_product_enums(product.id)

    seen = set()
    enums_unique = []
    for item in enums:
        key = (item["enum_definition"]["id"], item["enum_value"]["id"])
        if key not in seen:
            seen.add(key)
            enums_unique.append(item)

    return JsonResponse({
        "product": {
            "id": product.id,
            "name": product.name,
        },
        "enums": enums_unique
    })

@csrf_exempt
@require_http_methods(["PUT"])
def api_update_product_attribute(request):
    try:
        payload = _parse_json(request)
        attribute_id = payload.get("product_attribute_value_id")
        enum_value_id = payload.get("enum_value_id")
        if attribute_id in (None, "") or enum_value_id in (None, ""):
            return _json_error("product_attribute_value_id и enum_value_id обязательны")
        attribute = update_product_attribute(attribute_id, enum_value_id)
        return JsonResponse({"ok": True, "data": _serialize_product_attribute_value(attribute)})
    except (TypeError, ValueError) as e:
        return _json_error(str(e))

"Удалить характеристику товара (product_attribute_value) по id"
@csrf_exempt
@require_http_methods(["DELETE"])
def api_delete_product_attribute(request):
    try:
        payload = _parse_json(request)
        attribute_id = payload.get("product_attribute_value_id")
        if attribute_id in (None, ""):
            return _json_error("product_attribute_value_id обязателен")

        delete_product_attribute(int(attribute_id))
        return JsonResponse({"ok": True, "data": {"deleted": int(attribute_id)}})
    except (TypeError, ValueError) as e:
        return _json_error(str(e))

########################################################################################################################
"справочник"
########################################################################################################################
"Получить все определения параметров (parameter_definition)"
@require_http_methods(["GET"])
def api_parameters(request):
    params = get_all_parameter_definition()
    return JsonResponse({"ok": True, "data": [_serialize_parameter_definition(p) for p in params]})

"Получить параметры (parameter_definition) для категории с учетом наследования от родителей"
@require_http_methods(["GET"])
def api_parameters_for_category(request, category_id):
    params = get_class_parameters_with_inheritance(category_id)
    return JsonResponse({"ok": True, "data": [_serialize_parameter_definition(p) for p in params]})

"Создать новый параметр (parameter_definition) для категории (classifier_node)"
@csrf_exempt
@require_http_methods(["POST"])
def api_create_parameter(request):
    try:
        payload = _parse_json(request)
        pd = create_parameter_definition(
            classifier_node_id=payload.get("classifier_node_id"),
            name=payload.get("name"),
            unit_id=payload.get("unit_id") or None,
            value_type=payload.get("value_type"),
            sort_order=payload.get("sort_order", 0),
            is_required=payload.get("is_required", False),
            param_group=payload.get("param_group"),
            overrides_id=payload.get("overrides_id"),
        )
        return JsonResponse({"ok": True, "data": _serialize_parameter_definition(pd)})
    except (TypeError, ValueError, DatabaseError) as e:
        return _json_error(_db_message(e) if isinstance(e, DatabaseError) else str(e))

"Обновить параметр (parameter_definition) по id"
@csrf_exempt
@require_http_methods(["PUT"])
def api_update_parameter(request):
    try:
        payload = _parse_json(request)
        pd = update_parameter_definition(
            parameter_definition_id=payload.get("parameter_definition_id"),
            name=payload.get("name"),
            unit_id=payload.get("unit_id") or None,
            value_type=payload.get("value_type"),
            sort_order=payload.get("sort_order"),
            is_required=payload.get("is_required"),
            param_group=payload.get("param_group"),
            overrides_id=payload.get("overrides_id"),
        )
        return JsonResponse({"ok": True, "data": _serialize_parameter_definition(pd)})
    except (TypeError, ValueError, DatabaseError) as e:
        return _json_error(_db_message(e) if isinstance(e, DatabaseError) else str(e))

"Удалить параметр (parameter_definition) по id"
@csrf_exempt
@require_http_methods(["DELETE"])
def api_delete_parameter(request, param_def_id):
    try:
        delete_parameter_definition(param_def_id)
        return JsonResponse({"ok": True})
    except Exception as e:
        return _json_error(str(e))

"Создать измерение (unit_dimension) – нельзя дублировать имя"
@csrf_exempt
@require_http_methods(["POST"])
def api_create_unit_dimension(request):
    try:
        payload = _parse_json(request)
        ud = create_unit_dimension(payload.get("name"))
        return JsonResponse({"ok": True, "data": _serialize_unit_dimension(ud)})
    except (TypeError, ValueError) as e:
        return _json_error(str(e))

"Удалить измерение (unit_dimension) по id"
@csrf_exempt
@require_http_methods(["DELETE"])
def api_delete_unit_dimension(request, dimension_id):
    try:
        delete_unit_dimension(dimension_id)
        return JsonResponse({"ok": True})
    except Exception as e:
        return _json_error(str(e))

"Создать единицу измерения (unit)"
@csrf_exempt
@require_http_methods(["POST"])
def api_create_unit(request):
    try:
        payload = _parse_json(request)
        unit = create_unit(
            dimension_id=payload.get("dimension_id"),
            name=payload.get("name"),
            symbol=payload.get("symbol"),
            to_base_factor=payload.get("to_base_factor", 1),
            to_base_offset=payload.get("to_base_offset", 0),
        )
        return JsonResponse({"ok": True, "data": _serialize_unit(unit)})
    except (TypeError, ValueError) as e:
        return _json_error(str(e))

"Удалить единицу измерения (unit) по id"
@csrf_exempt
@require_http_methods(["DELETE"])
def api_delete_unit(request, unit_id):
    try:
        delete_unit(unit_id)
        return JsonResponse({"ok": True})
    except Exception as e:
        return _json_error(str(e))

"Создать значение параметра для товара (product_parameter_value), поддержка строковых, числовых и enum"
@csrf_exempt
@require_http_methods(["POST"])
def api_create_product_parameter_value(request):
    try:
        payload = _parse_json(request)

        value_int = payload.get("value_int")
        value_real = payload.get("value_real")
        value_enum_id = payload.get("value_enum_id")

        if value_int in ("", None):
            value_int = None
        else:
            value_int = int(value_int)
        if value_real in ("", None):
            value_real = None
        else:
            value_real = float(value_real)
        if value_enum_id in ("", None):
            value_enum_id = None
        else:
            value_enum_id = int(value_enum_id)

        ppv = create_product_parameter_value(
            product_id=payload.get("product_id"),
            parameter_definition_id=payload.get("parameter_definition_id"),
            value_str=payload.get("value_str"),
            value_int=value_int,
            value_real=value_real,
            value_enum_id=value_enum_id,   # передаём в сервис
        )
        return JsonResponse({"ok": True, "data": _serialize_product_parameter_value(ppv)})
    except (TypeError, ValueError) as e:
        return _json_error(str(e))

"Обновить значение параметра для товара (product_parameter_value) по id"
@csrf_exempt
@require_http_methods(["PUT"])
def api_update_product_parameter_value(request):
    try:
        payload = _parse_json(request)

        value_int = payload.get("value_int")
        value_real = payload.get("value_real")
        value_enum_id = payload.get("value_enum_id")
        if value_int in ("", None):
            value_int = None
        else:
            value_int = int(value_int)
        if value_real in ("", None):
            value_real = None
        else:
            value_real = float(value_real)
        if value_enum_id in ("", None):
            value_enum_id = None
        else:
            value_enum_id = int(value_enum_id)

        ppv = update_product_parameter_value(
            product_parameter_value_id=payload.get("product_parameter_value_id"),
            value_str=payload.get("value_str"),
            value_int=value_int,
            value_real=value_real,
            value_enum_id=value_enum_id,
        )
        return JsonResponse({"ok": True, "data": _serialize_product_parameter_value(ppv)})
    except (TypeError, ValueError) as e:
        return _json_error(str(e))

"Удалить значение параметра для товара (product_parameter_value) по id"
@csrf_exempt
@require_http_methods(["DELETE"])
def api_delete_product_parameter_value(request, ppv_id):
    try:
        delete_product_parameter_value(ppv_id)
        return JsonResponse({"ok": True})
    except Exception as e:
        return _json_error(str(e))

"Получить все товары по категории с выводом всех их параметров и атрибутов"
@require_http_methods(["GET"])
def api_products_with_params(request, category_id):   # параметр category_id, не classifier_node_id
    result = find_products_with_params_and_attrs(category_id)
    data = [{"product": _serialize_product(item["product"]),
             "parameters": item["parameters"],
             "attributes": item["attributes"]} for item in result]
    return JsonResponse({"ok": True, "data": data})

"""Фильтрация товаров по значениям параметров C УЧЁТОМ категории (category_id).
    filters = [{"parameter_definition_id": 10, "value_int": 1}, ...]
    Поддержка фильтров с min/max через operator (gte/lte) при необходимости.
"""
@csrf_exempt
@require_http_methods(["POST"])
def api_filter_products_by_params(request, category_id):
    try:
        payload = _parse_json(request)
        filters = payload.get("filters", [])

        # Преобразуем диапазон в два условий по одному параметру.
        expanded_filters = []
        for f in filters:
            if "min" in f or "max" in f:
                if "min" in f:
                    value_key = "value_int" if "value_int" in f else "value_real"
                    expanded_filters.append({
                        "parameter_definition_id": f["parameter_definition_id"],
                        "operator": "gte",
                        value_key: f["min"]
                    })
                if "max" in f:
                    value_key = "value_int" if "value_int" in f else "value_real"
                    expanded_filters.append({
                        "parameter_definition_id": f["parameter_definition_id"],
                        "operator": "lte",
                        value_key: f["max"]
                    })
            else:
                # Обычный фильтр с operator
                expanded_filters.append(f)

        products = filter_products_by_parameters(category_id, expanded_filters)
        return JsonResponse({"ok": True, "data": [_serialize_product(p) for p in products]})
    except (TypeError, ValueError) as e:
        return _json_error(str(e))

"Фильтрация товаров по значениям параметров без учета категории (аналогична фильтрации с category, но по всем товарам сразу)"
@csrf_exempt
@require_http_methods(["POST"])
def api_filter_products_by_params_no_class(request):
    try:
        payload = _parse_json(request)
        filters = payload.get("filters", [])
        products = filter_products_by_parameters_without_class(filters)
        return JsonResponse({"ok": True, "data": [_serialize_product(p) for p in products]})
    except (TypeError, ValueError) as e:
        return _json_error(str(e))

# ========== ОГРАНИЧЕНИЯ ДЛЯ ЧИСЛОВЫХ ПАРАМЕТРОВ ==========

"Получить ограничение (min/max) для числового параметра (parameter_definition_id)"
@require_http_methods(["GET"])
@csrf_exempt
def api_get_parameter_constraint(request, param_def_id):
    try:
        pd = ParameterDefinition.objects.get(id=param_def_id)
        if pd.value_type not in ('int', 'real'):
            return _json_error("Ограничения только для числовых параметров")
    except ParameterDefinition.DoesNotExist:
        return _json_error("Параметр не найден", 404)

    try:
        c = ParameterNumericConstraint.objects.get(parameter_definition_id=param_def_id)
        return JsonResponse({"ok": True, "data": {"min_value": float(c.min_value), "max_value": float(c.max_value)}})
    except ParameterNumericConstraint.DoesNotExist:
        return JsonResponse({"ok": True, "data": None})

"Создать ограничение (min/max) для числового параметра (parameter_definition_id)"
@require_http_methods(["POST"])
@csrf_exempt
def api_create_parameter_constraint(request):
    """
    Создать ограничение для параметра.
    Ожидает JSON:
    {
        "parameter_definition_id": 123,
        "min_value": 10.5,
        "max_value": 100.0
    }
    """
    try:
        payload = _parse_json(request)
        param_def_id = payload.get("parameter_definition_id")
        min_val = payload.get("min_value")
        max_val = payload.get("max_value")

        if not param_def_id:
            return _json_error("parameter_definition_id обязателен")
        if min_val is None or max_val is None:
            return _json_error("Необходимы min_value и max_value")

        # Проверка существования параметра и его типа
        try:
            pd = ParameterDefinition.objects.get(id=param_def_id)
            if pd.value_type not in ('int', 'real'):
                return _json_error("Ограничения можно задавать только для числовых параметров")
        except ParameterDefinition.DoesNotExist:
            return _json_error("Параметр не найден", 404)

        min_val = float(min_val)
        max_val = float(max_val)
        if min_val > max_val:
            return _json_error("min_value не может быть больше max_value")

        # Проверяем, нет ли уже ограничения (чтобы случайно не перезаписать)
        if ParameterNumericConstraint.objects.filter(parameter_definition_id=param_def_id).exists():
            return _json_error("Ограничение уже существует. Используйте обновление.")

        c = ParameterNumericConstraint.objects.create(
            parameter_definition_id=param_def_id,
            min_value=min_val,
            max_value=max_val
        )
        return JsonResponse({
            "ok": True,
            "data": {
                "min_value": float(c.min_value),
                "max_value": float(c.max_value)
            }
        })
    except Exception as e:
        return _json_error(str(e))

"Обновить существующее ограничение (min/max) для числового параметра (parameter_definition_id)"
@require_http_methods(["POST", "PUT"])
@csrf_exempt
def api_update_parameter_constraint(request):
    """
    Обновить существующее ограничение для параметра.
    Ожидает JSON:
    {
        "parameter_definition_id": 123,
        "min_value": 10.5,
        "max_value": 100.0
    }
    """
    try:
        payload = _parse_json(request)
        param_def_id = payload.get("parameter_definition_id")
        min_val = payload.get("min_value")
        max_val = payload.get("max_value")

        if not param_def_id:
            return _json_error("parameter_definition_id обязателен")
        if min_val is None or max_val is None:
            return _json_error("Необходимы min_value и max_value")

        min_val = float(min_val)
        max_val = float(max_val)
        if min_val > max_val:
            return _json_error("min_value не может быть больше max_value")

        c = ParameterNumericConstraint.objects.get(parameter_definition_id=param_def_id)
        c.min_value = min_val
        c.max_value = max_val
        c.save()

        return JsonResponse({
            "ok": True,
            "data": {
                "min_value": float(c.min_value),
                "max_value": float(c.max_value)
            }
        })
    except ParameterNumericConstraint.DoesNotExist:
        return _json_error("Ограничение не найдено", 404)
    except Exception as e:
        return _json_error(str(e))

"Удалить ограничение (min/max) для числового параметра (parameter_definition_id)"
@require_http_methods(["DELETE"])
@csrf_exempt
def api_delete_parameter_constraint(request, param_def_id):
    try:
        c = ParameterNumericConstraint.objects.get(parameter_definition_id=param_def_id)
        c.delete()
        return JsonResponse({"ok": True, "message": "Ограничение удалено"})
    except ParameterNumericConstraint.DoesNotExist:
        return JsonResponse({"ok": True, "message": "Ограничение не существовало"})

"Допустимые значения перечисления параметра (сужение при переопределении). Пустой набор = без ограничений"
@require_http_methods(["GET", "POST"])
def api_parameter_enum_allowed(request, param_def_id):
    pd = ParameterDefinition.objects.filter(pk=param_def_id).first()
    if pd is None:
        return _json_error("Параметр не найден", 404)
    if pd.value_type != "enum":
        return _json_error("Допустимые значения задаются только для перечислений")
    if request.method == "POST" and pd.overrides_id is None:
        return _json_error("У базового параметра допустимы все значения перечисления; "
                           "сужайте набор в переопределении дочернего класса")
    if request.method == "GET":
        with connection.cursor() as cursor:
            cursor.execute(
                "SELECT enum_value_id FROM parameter_enum_allowed WHERE parameter_definition_id = %s ORDER BY enum_value_id",
                [param_def_id])
            ids = [r[0] for r in cursor.fetchall()]
        return JsonResponse({"ok": True, "data": {"enum_value_ids": ids}})
    try:
        payload = _parse_json(request)
        ids = payload.get("enum_value_ids", [])
        if not isinstance(ids, list) or any(type(i) is not int for i in ids):
            raise ValueError("Список допустимых значений должен быть списком идентификаторов")
        with transaction.atomic(), connection.cursor() as cursor:
            cursor.execute("DELETE FROM parameter_enum_allowed WHERE parameter_definition_id = %s", [param_def_id])
            for value_id in ids:
                cursor.execute(
                    "INSERT INTO parameter_enum_allowed(parameter_definition_id, enum_value_id) VALUES (%s, %s)",
                    [param_def_id, value_id])
        return JsonResponse({"ok": True, "data": {"enum_value_ids": ids}})
    except (ValueError, TypeError, KeyError, DatabaseError) as e:
        return _json_error(_db_message(e) if isinstance(e, DatabaseError) else str(e))

# ========== ЧТЕНИЕ ЗНАЧЕНИЙ ПАРАМЕТРОВ ПРОДУКТОВ ==========

"Получить все значения параметров (product_parameter_value) для товара по его id"
@require_http_methods(["GET"])
def api_product_parameter_values(request, product_id):
    """Возвращает все значения параметров для данного продукта."""
    ppvs = ProductParameterValue.objects.filter(product_id=product_id).select_related('parameter_definition')
    data = [_serialize_product_parameter_value(p) for p in ppvs]
    return JsonResponse({"ok": True, "data": data})

"Получить значение одного параметра для товара (product), по product_id и param_def_id"
@require_http_methods(["GET"])
def api_get_parameter_value(request, product_id, param_def_id):
    """Возвращает значение конкретного параметра для продукта (или null)."""
    try:
        ppv = ProductParameterValue.objects.get(product_id=product_id, parameter_definition_id=param_def_id)
        return JsonResponse({"ok": True, "data": _serialize_product_parameter_value(ppv)})
    except ProductParameterValue.DoesNotExist:
        return JsonResponse({"ok": True, "data": None})

# ========== АГРЕГАТЫ ПАРАМЕТРОВ ==========

"Получить агрегаты по параметрам из mv_parameter_aggregates (среднее, мин, макс и т.д.), фильтрация по категории через ?category_id="
@require_http_methods(["GET"])
def api_parameter_aggregates(request):
    """
    Возвращает агрегаты из материализованного представления mv_parameter_aggregates.
    Можно фильтровать по category_id (classifier_node_id) через параметр ?category_id=...
    """
    category_id = request.GET.get("category_id")
    try:
        with connection.cursor() as cursor:
            sql = """
                SELECT
                    classifier_node_id,
                    parameter_definition_id,
                    param_name,
                    value_type,
                    total_products,
                    filled_count,
                    avg_numeric,
                    min_numeric,
                    max_numeric,
                    sum_numeric
                FROM mv_parameter_aggregates
            """
            params = []
            if category_id:
                sql += " WHERE classifier_node_id = %s"
                params.append(int(category_id))
            sql += " ORDER BY classifier_node_id, param_name"
            cursor.execute(sql, params)
            rows = cursor.fetchall()
        data = [
            {
                "category_id": r[0],
                "parameter_definition_id": r[1],
                "param_name": r[2],
                "value_type": r[3],
                "total_products": r[4],
                "filled_count": r[5],
                "avg_numeric": float(r[6]) if r[6] is not None else None,
                "min_numeric": float(r[7]) if r[7] is not None else None,
                "max_numeric": float(r[8]) if r[8] is not None else None,
                "sum_numeric": float(r[9]) if r[9] is not None else None,
            }
            for r in rows
        ]
        return JsonResponse({"ok": True, "data": data})
    except Exception as e:
        return _json_error(str(e))

"Обновить агрегаты (REFRESH MATERIALIZED VIEW mv_parameter_aggregates)"
@require_http_methods(["POST"])
@csrf_exempt
def api_refresh_aggregates(request):
    """Обновляет материализованное представление агрегатов."""
    try:
        with connection.cursor() as cursor:
            cursor.execute("REFRESH MATERIALIZED VIEW CONCURRENTLY mv_parameter_aggregates")
        return JsonResponse({"ok": True, "message": "Агрегаты обновлены"})
    except Exception as e:
        return _json_error(str(e))

"Получить список всех размерностей измерения (unit_dimension)"
@require_http_methods(["GET"])
def api_unit_dimensions(request):
    """Список всех размерностей."""
    dimensions = UnitDimension.objects.all().order_by('name')
    data = [_serialize_unit_dimension(d) for d in dimensions]
    return JsonResponse({"ok": True, "data": data})

"Получить одну размерность (unit_dimension) по id"
@require_http_methods(["GET"])
def api_unit_dimension_detail(request, dimension_id):
    """Получить одну размерность по id."""
    try:
        dim = UnitDimension.objects.get(id=dimension_id)
        return JsonResponse({"ok": True, "data": _serialize_unit_dimension(dim)})
    except UnitDimension.DoesNotExist:
        return _json_error("Размерность не найдена", 404)

"Обновить название размерности (unit_dimension)"
@csrf_exempt
@require_http_methods(["PUT"])
def api_update_unit_dimension(request):
    """Обновить название размерности."""
    try:
        payload = _parse_json(request)
        dim_id = payload.get("unit_dimension_id")
        new_name = payload.get("name", "").strip()
        if not dim_id or not new_name:
            return _json_error("unit_dimension_id и name обязательны")
        dim = UnitDimension.objects.get(id=dim_id)
        dim.name = new_name
        dim.save()
        return JsonResponse({"ok": True, "data": _serialize_unit_dimension(dim)})
    except UnitDimension.DoesNotExist:
        return _json_error("Размерность не найдена", 404)
    except Exception as e:
        return _json_error(str(e))

"Получить список всех единиц измерения (unit), вместе с размерностью"
@require_http_methods(["GET"])
def api_units(request):
    """Список всех единиц измерения (с присоединённой размерностью)."""
    units = Unit.objects.select_related('dimension').all().order_by('dimension__name', 'name')
    data = [_serialize_unit(u) for u in units]
    return JsonResponse({"ok": True, "data": data})

"Получить одну единицу измерения (unit) по id"
@require_http_methods(["GET"])
def api_unit_detail(request, unit_id):
    """Получить одну единицу по id."""
    try:
        unit = Unit.objects.select_related('dimension').get(id=unit_id)
        return JsonResponse({"ok": True, "data": _serialize_unit(unit)})
    except Unit.DoesNotExist:
        return _json_error("Единица не найдена", 404)

"Получить все единицы измерения (unit), принадлежащие указанной размерности (dimension_id)"
@require_http_methods(["GET"])
def api_units_by_dimension(request, dimension_id):
    """Список единиц, принадлежащих указанной размерности."""
    units = Unit.objects.filter(dimension_id=dimension_id).select_related('dimension').order_by('name')
    data = [_serialize_unit(u) for u in units]
    return JsonResponse({"ok": True, "data": data})

"Обновить поля (имя, символ, коэффициенты, размерность) для единицы измерения (unit)"
@csrf_exempt
@require_http_methods(["PUT"])
def api_update_unit(request):
    """Обновить поля единицы измерения."""
    try:
        payload = _parse_json(request)
        unit_id = payload.get("unit_id")
        if not unit_id:
            return _json_error("unit_id обязателен")
        unit = Unit.objects.get(id=unit_id)
        if "name" in payload:
            unit.name = payload["name"].strip()
        if "symbol" in payload:
            unit.symbol = payload["symbol"].strip()
        if "to_base_factor" in payload:
            unit.to_base_factor = payload["to_base_factor"]
        if "to_base_offset" in payload:
            unit.to_base_offset = payload["to_base_offset"]
        if "dimension_id" in payload:
            unit.dimension_id = payload["dimension_id"]
        unit.save()
        return JsonResponse({"ok": True, "data": _serialize_unit(unit)})
    except Unit.DoesNotExist:
        return _json_error("Единица не найдена", 404)
    except Exception as e:
        return _json_error(str(e))

# ========== HELPER ==========
"Получить все допустимые типы значений параметров (для фронта)"
@require_http_methods(["GET"])
def api_parameter_value_types(request):
    """Возвращает список допустимых типов значений параметров."""
    types = [{'value': 'str', 'label': 'Строка'},
             {'value': 'int', 'label': 'Целое число'},
             {'value': 'real', 'label': 'Вещественное число'},
             {'value': 'enum', 'label': 'Перечисление'}]
    return JsonResponse({"ok": True, "data": types})

# ========== СПЕЦИФИКАЦИЯ (BOM) ==========

def _serialize_db_row(row):
    return {k: float(v) if isinstance(v, Decimal) else v for k, v in row.items()}

def _serialize_bom_change(change):
    return {
        "id": change.id,
        "product_id": change.product_id,
        "change_no": change.change_no,
        "description": change.description,
        "author": change.author,
        "created_at": change.created_at.isoformat() if change.created_at else None,
    }


"Строка состава из модели BomItem. Изделие и ЕИ нужны для названия и символа — их берём запросами"
def _serialize_bom_item(item):
    component = Product.objects.filter(id=item.component_id).first()
    unit = Unit.objects.filter(id=item.unit_id).first()
    return {
        "id": item.id,
        "parent_product_id": item.parent_product_id,
        "component_id": item.component_id,
        "component_name": component.name if component else None,
        "component_designation": component.designation if component else None,
        "product_type_code": component.product_type_id if component else None,
        "position_no": item.position_no,
        "quantity": float(item.quantity) if item.quantity is not None else None,
        "per_quantity": float(item.per_quantity) if item.per_quantity is not None else None,
        "unit_id": item.unit_id,
        "unit_symbol": unit.symbol if unit else None,
        "is_base": bool(item.is_base),
    }

"Строка эффектного состава из bom_effective: названия и символы уже в самой строке, доп. запросов нет"
def _serialize_bom_row(row):
    return {
        "id": row["id"],
        "parent_product_id": row["parent_product_id"],
        "component_id": row["component_id"],
        "component_name": row["component_name"],
        "component_designation": row["component_designation"],
        "product_type_code": row["product_type_code"],
        "position_no": row["position_no"],
        "quantity": float(row["quantity"]) if row["quantity"] is not None else None,
        "per_quantity": float(row["per_quantity"]) if row["per_quantity"] is not None else None,
        "unit_id": row["unit_id"],
        "unit_symbol": row["unit_symbol"],
        "is_base": bool(row["is_base"]),
    }

"Список строк состава изделия для редактора"
@require_http_methods(["GET"])
def api_bom_items(request, product_id):
    try:
        rows = list_bom_items(product_id)
        return JsonResponse({"ok": True, "data": [_serialize_bom_row(r) for r in rows]})
    except (TypeError, ValueError) as e:
        return _json_error(str(e))

"Добавить строку состава изделия. Изменение регистрируется сервисом в той же транзакции"
@csrf_exempt
@require_http_methods(["POST"])
def api_create_bom_item(request):
    try:
        payload = _parse_json(request)
        row = create_bom_item(
            parent_product_id=payload.get("parent_product_id"),
            component_id=payload.get("component_id"),
            quantity=payload.get("quantity"),
            per_quantity=payload.get("per_quantity", 1),
            unit_id=payload.get("unit_id"),
            position_no=payload.get("position_no"),
            is_base=payload.get("is_base", False),
            author=request.user.get_username(),
            change_description=payload.get("change_description"),
        )
        return JsonResponse({"ok": True, "data": _serialize_bom_item(row)})
    except (TypeError, ValueError) as e:
        return _json_error(str(e))

"Редактировать строку состава изделия. Изменение регистрируется сервисом в той же транзакции"
@csrf_exempt
@require_http_methods(["PUT"])
def api_update_bom_item(request):
    try:
        payload = _parse_json(request)
        row = update_bom_item(
            bom_item_id=payload.get("bom_item_id"),
            quantity=payload.get("quantity"),
            per_quantity=payload.get("per_quantity"),
            unit_id=payload.get("unit_id"),
            position_no=payload.get("position_no"),
            is_base=payload.get("is_base"),
            author=request.user.get_username(),
            change_description=payload.get("change_description"),
        )
        return JsonResponse({"ok": True, "data": _serialize_bom_item(row)})
    except (TypeError, ValueError) as e:
        return _json_error(str(e))

"Удалить строку состава изделия. Изменение регистрируется сервисом в той же транзакции"
@csrf_exempt
@require_http_methods(["DELETE"])
def api_delete_bom_item(request, bom_item_id):
    try:
        payload = _parse_json(request) if request.body else {}
        delete_bom_item(
            bom_item_id,
            author=request.user.get_username(),
            change_description=payload.get("change_description"),
        )
        return JsonResponse({"ok": True})
    except (TypeError, ValueError) as e:
        return _json_error(str(e))

"Дерево состава изделия на всю глубину (find_bom)"
@require_http_methods(["GET"])
def api_bom_tree(request, product_id):
    try:
        rows = find_bom(product_id)
        return JsonResponse({"ok": True, "data": [_serialize_db_row(r) for r in rows]})
    except (TypeError, ValueError) as e:
        return _json_error(str(e))

"Сводные нормы расхода (calc_bom). ?quantity=1000&class_id=22 - class_id необязателен"
@require_http_methods(["GET"])
def api_bom_calc(request, product_id):
    try:
        class_id = request.GET.get("class_id") or None
        rows = calc_bom(product_id, request.GET.get("quantity", 1), class_id)
        return JsonResponse({"ok": True, "data": [_serialize_db_row(r) for r in rows]})
    except (TypeError, ValueError) as e:
        return _json_error(str(e))

"Классы, в которых у изделия есть ресурсы: для выбора в расчёте потребности"
@require_http_methods(["GET"])
def api_bom_calc_classes(request, product_id):
    try:
        rows = calc_bom_classes(product_id, request.GET.get("quantity", 1))
        return JsonResponse({"ok": True, "data": [_serialize_db_row(r) for r in rows]})
    except (TypeError, ValueError) as e:
        return _json_error(str(e))

"Сводные нормы расхода по классам ресурсов (calc_bom_by_class). ?quantity=1000"
@require_http_methods(["GET"])
def api_bom_calc_by_class(request, product_id):
    try:
        rows = calc_bom_by_class(product_id, request.GET.get("quantity", 1))
        return JsonResponse({"ok": True, "data": [_serialize_db_row(r) for r in rows]})
    except (TypeError, ValueError) as e:
        return _json_error(str(e))

"Создать модификацию изделия. {base_product_id, name, designation}"
@csrf_exempt
@require_http_methods(["POST"])
def api_create_modification(request):
    try:
        payload = _parse_json(request)
        product = create_modification(
            base_product_id=payload.get("base_product_id"),
            name=payload.get("name"),
            designation=payload.get("designation"),
        )
        return JsonResponse({"ok": True, "data": _serialize_product(product)})
    except (TypeError, ValueError) as e:
        return _json_error(str(e))

"Зарегистрировать изменение спецификации изделия. {product_id, description}"
@csrf_exempt
@require_http_methods(["POST"])
def api_register_change(request):
    try:
        payload = _parse_json(request)
        change = register_change(
            payload.get("product_id"),
            payload.get("description"),
            author=request.user.get_username(),
        )
        return JsonResponse({"ok": True, "data": _serialize_bom_change(change)})
    except (TypeError, ValueError) as e:
        return _json_error(str(e))

"История изменений спецификации изделия"
@require_http_methods(["GET"])
def api_bom_changes(request, product_id):
    try:
        changes = get_bom_changes(product_id)
        return JsonResponse({"ok": True, "data": [_serialize_bom_change(c) for c in changes]})
    except (TypeError, ValueError) as e:
        return _json_error(str(e))

"Связи изделия: базовая версия, модификации и где используется как компонент"
@require_http_methods(["GET"])
def api_bom_product_relations(request, product_id):
    try:
        return JsonResponse({"ok": True, "data": get_product_relations(product_id)})
    except (TypeError, ValueError) as e:
        return _json_error(str(e))


"Журнал правок состава изделия, сначала свежие"
@require_http_methods(["GET"])
def api_bom_change_log(request, product_id):
    try:
        rows = get_bom_change_log(product_id)
        return JsonResponse({"ok": True, "data": [_serialize_db_row(r) for r in rows]})
    except (TypeError, ValueError) as e:
        return _json_error(str(e))

########################################################################################################################
"справочники техпроцесса"
########################################################################################################################
from django.db import transaction
from core.models import OperationClass, WorkCenterGroup, Profession, Tooling
from .service import (
    get_operation_class_tree, create_operation_class, update_operation_class,
    move_operation_class, delete_operation_class,
    get_work_center_group_tree, create_work_center_group, update_work_center_group,
    move_work_center_group, delete_work_center_group,
    get_all_professions, create_profession, update_profession, delete_profession,
    get_all_tooling, create_tooling, update_tooling, delete_tooling,
)

def _serialize_tree_node(n):
    return {
        "id": n.id,
        "name": n.name,
        "parent_id": n.parent_id,
        "level": getattr(n, "level", 0),
        "sort_order": n.sort_order,
    }

def _serialize_profession(p):
    return {
        "id": p.id,
        "name": p.name,
        "grade": p.grade,
        "hourly_rate": float(p.hourly_rate),
    }

def _serialize_tooling(t):
    return {
        "id": t.id,
        "designation": t.designation,
        "name": t.name,
        "tooling_type": t.tooling_type,
    }

"Обновление узла дерева-справочника: переименование и/или смена родителя одним запросом"
def _update_tree_from_payload(model, update_fn, move_fn, id_key, payload):
    node_id = payload.get(id_key)
    if node_id in (None, ""):
        raise ValueError(f"{id_key} обязателен")

    node = model.objects.filter(id=int(node_id)).first()
    if node is None:
        raise ValueError("Запись не найдена")

    with transaction.atomic():
        if "name" in payload:
            node = update_fn(node.id, payload.get("name"))
        if "parent_id" in payload:
            new_parent = payload.get("parent_id")
            new_parent = None if new_parent in ("", None) else int(new_parent)
            if new_parent != node.parent_id:
                node = move_fn(node.id, new_parent)
    return node

# ---------- классы операций ----------

"Получить дерево классов операций с уровнями вложенности"
@require_http_methods(["GET"])
def api_operation_classes(request):
    return JsonResponse({"ok": True, "data": [_serialize_tree_node(n) for n in get_operation_class_tree()]})

"Создать класс операций. {name, parent_id}"
@csrf_exempt
@require_http_methods(["POST"])
def api_create_operation_class(request):
    try:
        payload = _parse_json(request)
        node = create_operation_class(payload.get("name"), payload.get("parent_id"))
        return JsonResponse({"ok": True, "data": _serialize_tree_node(node)})
    except (TypeError, ValueError) as e:
        return _json_error(str(e))

"Обновить класс операций (название и/или родителя). {operation_class_id, name, parent_id}"
@csrf_exempt
@require_http_methods(["PUT"])
def api_update_operation_class(request):
    try:
        payload = _parse_json(request)
        node = _update_tree_from_payload(OperationClass, update_operation_class, move_operation_class,
                                         "operation_class_id", payload)
        return JsonResponse({"ok": True, "data": _serialize_tree_node(node)})
    except (TypeError, ValueError) as e:
        return _json_error(str(e))

"Удалить класс операций по id"
@csrf_exempt
@require_http_methods(["DELETE"])
def api_delete_operation_class(request, operation_class_id):
    try:
        delete_operation_class(operation_class_id)
        return JsonResponse({"ok": True})
    except (TypeError, ValueError) as e:
        return _json_error(str(e))

# ---------- группы рабочих центров (ГРЦ) ----------

"Получить дерево групп рабочих центров с уровнями вложенности"
@require_http_methods(["GET"])
def api_work_center_groups(request):
    return JsonResponse({"ok": True, "data": [_serialize_tree_node(n) for n in get_work_center_group_tree()]})

"Создать группу рабочих центров. {name, parent_id}"
@csrf_exempt
@require_http_methods(["POST"])
def api_create_work_center_group(request):
    try:
        payload = _parse_json(request)
        node = create_work_center_group(payload.get("name"), payload.get("parent_id"))
        return JsonResponse({"ok": True, "data": _serialize_tree_node(node)})
    except (TypeError, ValueError) as e:
        return _json_error(str(e))

"Обновить группу рабочих центров (название и/или родителя). {work_center_group_id, name, parent_id}"
@csrf_exempt
@require_http_methods(["PUT"])
def api_update_work_center_group(request):
    try:
        payload = _parse_json(request)
        node = _update_tree_from_payload(WorkCenterGroup, update_work_center_group, move_work_center_group,
                                         "work_center_group_id", payload)
        return JsonResponse({"ok": True, "data": _serialize_tree_node(node)})
    except (TypeError, ValueError) as e:
        return _json_error(str(e))

"Удалить группу рабочих центров по id"
@csrf_exempt
@require_http_methods(["DELETE"])
def api_delete_work_center_group(request, work_center_group_id):
    try:
        delete_work_center_group(work_center_group_id)
        return JsonResponse({"ok": True})
    except (TypeError, ValueError) as e:
        return _json_error(str(e))

# ---------- профессии ----------

"Получить все профессии"
@require_http_methods(["GET"])
def api_professions(request):
    return JsonResponse({"ok": True, "data": [_serialize_profession(p) for p in get_all_professions()]})

"Создать профессию. {name, grade, hourly_rate}"
@csrf_exempt
@require_http_methods(["POST"])
def api_create_profession(request):
    try:
        payload = _parse_json(request)
        profession = create_profession(payload.get("name"), payload.get("grade"), payload.get("hourly_rate"))
        return JsonResponse({"ok": True, "data": _serialize_profession(profession)})
    except (TypeError, ValueError) as e:
        return _json_error(str(e))

"Обновить профессию. {profession_id, name, grade, hourly_rate}"
@csrf_exempt
@require_http_methods(["PUT"])
def api_update_profession(request):
    try:
        payload = _parse_json(request)
        profession = update_profession(
            profession_id=payload.get("profession_id"),
            name=payload.get("name"),
            grade=payload.get("grade"),
            hourly_rate=payload.get("hourly_rate"),
        )
        return JsonResponse({"ok": True, "data": _serialize_profession(profession)})
    except (TypeError, ValueError) as e:
        return _json_error(str(e))

"Удалить профессию по id"
@csrf_exempt
@require_http_methods(["DELETE"])
def api_delete_profession(request, profession_id):
    try:
        delete_profession(profession_id)
        return JsonResponse({"ok": True})
    except (TypeError, ValueError) as e:
        return _json_error(str(e))

# ---------- инструмент и оснастка ----------

"Получить весь инструмент и оснастку"
@require_http_methods(["GET"])
def api_tooling_list(request):
    return JsonResponse({"ok": True, "data": [_serialize_tooling(t) for t in get_all_tooling()]})

"Создать инструмент или оснастку. {designation, name, tooling_type}"
@csrf_exempt
@require_http_methods(["POST"])
def api_create_tooling(request):
    try:
        payload = _parse_json(request)
        tooling = create_tooling(payload.get("designation"), payload.get("name"),
                                 payload.get("tooling_type", "tool"))
        return JsonResponse({"ok": True, "data": _serialize_tooling(tooling)})
    except (TypeError, ValueError) as e:
        return _json_error(str(e))

"Обновить инструмент или оснастку. {tooling_id, designation, name, tooling_type}"
@csrf_exempt
@require_http_methods(["PUT"])
def api_update_tooling(request):
    try:
        payload = _parse_json(request)
        tooling = update_tooling(
            tooling_id=payload.get("tooling_id"),
            designation=payload.get("designation"),
            name=payload.get("name"),
            tooling_type=payload.get("tooling_type"),
        )
        return JsonResponse({"ok": True, "data": _serialize_tooling(tooling)})
    except (TypeError, ValueError) as e:
        return _json_error(str(e))

"Удалить инструмент или оснастку по id"
@csrf_exempt
@require_http_methods(["DELETE"])
def api_delete_tooling(request, tooling_id):
    try:
        delete_tooling(tooling_id)
        return JsonResponse({"ok": True})
    except (TypeError, ValueError) as e:
        return _json_error(str(e))


########################################################################################################################
"маршрутная технология"
########################################################################################################################


def _serialize_route(r):
    return {
        "id": r.id,
        "product_id": r.product_id,
        "product_name": r.product.name,
        "product_designation": r.product.designation,
        "route_no": r.route_no,
        "name": r.name,
    }

def _serialize_route_operation(o):
    return {
        "id": o.id,
        "route_id": o.route_id,
        "position_no": o.position_no,
        "name": o.name,
        "operation_class_id": o.operation_class_id,
        "work_center_group_id": o.work_center_group_id,
        "profession_id": o.profession_id,
        "time_norm": float(o.time_norm),
        "setup_time": float(o.setup_time),
        "result_state": o.result_state,
        "time_unit_id": o.time_unit_id,
    }

def _serialize_operation_tool(t):
    return {
        "id": t.id,
        "route_operation_id": t.route_operation_id,
        "tooling_id": t.tooling_id,
        "quantity": t.quantity,
    }

def _serialize_operation_material(m):
    return {
        "id": m.id,
        "route_operation_id": m.route_operation_id,
        "product_id": m.product_id,
        "source_operation_id": m.source_operation_id,
        "quantity": float(m.quantity),
        "per_quantity": float(m.per_quantity),
        "unit_id": m.unit_id,
    }

# ---------- маршруты ----------

"Изделия, для которых можно создать маршрут (изготавливаемые), с количеством уже созданных маршрутов"
@require_http_methods(["GET"])
def api_routable_products(request):
    try:
        return JsonResponse({"ok": True, "data": [_serialize_db_row(r) for r in get_routable_products()]})
    except (TypeError, ValueError) as e:
        return _json_error(str(e))

"Список маршрутов. ?product_id=15 - только маршруты этого изделия"
@require_http_methods(["GET"])
def api_routes(request):
    try:
        routes = get_routes(request.GET.get("product_id"))
        return JsonResponse({"ok": True, "data": [_serialize_route(r) for r in routes]})
    except (TypeError, ValueError) as e:
        return _json_error(str(e))

"Маршрут целиком: операции по порядку, у каждой ГРЦ, профессия, время, инструмент и материалы"
@require_http_methods(["GET"])
def api_route_details(request, route_id):
    try:
        return JsonResponse({"ok": True, "data": get_route_details(route_id)})
    except (TypeError, ValueError) as e:
        return _json_error(str(e))

"Создать маршрут изделия. {product_id, name, route_no}"
@csrf_exempt
@require_http_methods(["POST"])
def api_create_route(request):
    try:
        payload = _parse_json(request)
        route = create_route(payload.get("product_id"), payload.get("name"), payload.get("route_no"))
        return JsonResponse({"ok": True, "data": _serialize_route(route)})
    except (TypeError, ValueError) as e:
        return _json_error(str(e))

"Переименовать маршрут. {route_id, name}"
@csrf_exempt
@require_http_methods(["PUT"])
def api_update_route(request):
    try:
        payload = _parse_json(request)
        route = update_route(payload.get("route_id"), payload.get("name"))
        return JsonResponse({"ok": True, "data": _serialize_route(route)})
    except (TypeError, ValueError) as e:
        return _json_error(str(e))

"Удалить маршрут вместе с операциями"
@csrf_exempt
@require_http_methods(["DELETE"])
def api_delete_route(request, route_id):
    try:
        delete_route(route_id)
        return JsonResponse({"ok": True})
    except (TypeError, ValueError) as e:
        return _json_error(str(e))

# ---------- операции маршрута ----------

"""Добавить операцию в маршрут.
    {route_id, name, operation_class_id, work_center_group_id, profession_id,
     time_norm, setup_time, time_unit_id, result_state, position_no}"""
@csrf_exempt
@require_http_methods(["POST"])
def api_create_route_operation(request):
    try:
        payload = _parse_json(request)
        operation = create_route_operation(
            route_id=payload.get("route_id"),
            name=payload.get("name"),
            operation_class_id=payload.get("operation_class_id"),
            work_center_group_id=payload.get("work_center_group_id"),
            profession_id=payload.get("profession_id"),
            time_norm=payload.get("time_norm"),
            setup_time=payload.get("setup_time", 0),
            result_state=payload.get("result_state", ""),
            time_unit_id=payload.get("time_unit_id"),
            position_no=payload.get("position_no"),
        )
        return JsonResponse({"ok": True, "data": _serialize_route_operation(operation)})
    except (TypeError, ValueError) as e:
        return _json_error(str(e))

"Изменить выбранные поля операции маршрута"
@csrf_exempt
@require_http_methods(["PUT"])
def api_update_route_operation(request):
    try:
        payload = _parse_json(request)
        operation = update_route_operation(
            operation_id=payload.get("operation_id"),
            name=payload.get("name"),
            operation_class_id=payload.get("operation_class_id"),
            work_center_group_id=payload.get("work_center_group_id"),
            profession_id=payload.get("profession_id"),
            time_norm=payload.get("time_norm"),
            setup_time=payload.get("setup_time"),
            result_state=payload.get("result_state"),
            time_unit_id=payload.get("time_unit_id"),
            position_no=payload.get("position_no"),
        )
        return JsonResponse({"ok": True, "data": _serialize_route_operation(operation)})
    except (TypeError, ValueError) as e:
        return _json_error(str(e))

"Переместить операцию на другую позицию. {operation_id, position_no}"
@csrf_exempt
@require_http_methods(["PUT"])
def api_move_route_operation(request):
    try:
        payload = _parse_json(request)
        operation = move_route_operation(payload.get("operation_id"), payload.get("position_no"))
        return JsonResponse({"ok": True, "data": _serialize_route_operation(operation)})
    except (TypeError, ValueError) as e:
        return _json_error(str(e))

"Удалить операцию маршрута"
@csrf_exempt
@require_http_methods(["DELETE"])
def api_delete_route_operation(request, operation_id):
    try:
        delete_route_operation(operation_id)
        return JsonResponse({"ok": True})
    except (TypeError, ValueError) as e:
        return _json_error(str(e))

# ---------- инструмент и оснастка операции ----------

"Добавить инструмент в операцию. {operation_id, tooling_id, quantity}"
@csrf_exempt
@require_http_methods(["POST"])
def api_add_operation_tool(request):
    try:
        payload = _parse_json(request)
        item = add_operation_tool(payload.get("operation_id"), payload.get("tooling_id"),
                                  payload.get("quantity", 1))
        return JsonResponse({"ok": True, "data": _serialize_operation_tool(item)})
    except (TypeError, ValueError) as e:
        return _json_error(str(e))

"Изменить количество инструмента в операции. {operation_tool_id, quantity}"
@csrf_exempt
@require_http_methods(["PUT"])
def api_update_operation_tool(request):
    try:
        payload = _parse_json(request)
        item = update_operation_tool(payload.get("operation_tool_id"), payload.get("quantity"))
        return JsonResponse({"ok": True, "data": _serialize_operation_tool(item)})
    except (TypeError, ValueError) as e:
        return _json_error(str(e))

"Убрать инструмент из операции"
@csrf_exempt
@require_http_methods(["DELETE"])
def api_delete_operation_tool(request, operation_tool_id):
    try:
        delete_operation_tool(operation_tool_id)
        return JsonResponse({"ok": True})
    except (TypeError, ValueError) as e:
        return _json_error(str(e))

# ---------- материалы и комплектующие операции ----------

"Добавить материал в операцию. {operation_id, product_id, quantity, per_quantity, unit_id, source_operation_id}"
@csrf_exempt
@require_http_methods(["POST"])
def api_add_operation_material(request):
    try:
        payload = _parse_json(request)
        item = add_operation_material(
            operation_id=payload.get("operation_id"),
            product_id=payload.get("product_id"),
            quantity=payload.get("quantity"),
            per_quantity=payload.get("per_quantity", 1),
            unit_id=payload.get("unit_id"),
            source_operation_id=payload.get("source_operation_id"),
        )
        return JsonResponse({"ok": True, "data": _serialize_operation_material(item)})
    except (TypeError, ValueError) as e:
        return _json_error(str(e))

"Изменить выбранные поля материала операции. source_operation_id=null снимает ссылку"
@csrf_exempt
@require_http_methods(["PUT"])
def api_update_operation_material(request):
    try:
        payload = _parse_json(request)
        source = {"source_operation_id": payload["source_operation_id"]} if "source_operation_id" in payload else {}
        item = update_operation_material(
            operation_material_id=payload.get("operation_material_id"),
            quantity=payload.get("quantity"),
            per_quantity=payload.get("per_quantity"),
            unit_id=payload.get("unit_id"),
            product_id=payload.get("product_id"),
            **source,
        )
        return JsonResponse({"ok": True, "data": _serialize_operation_material(item)})
    except (TypeError, ValueError) as e:
        return _json_error(str(e))

"Убрать материал из операции"
@csrf_exempt
@require_http_methods(["DELETE"])
def api_delete_operation_material(request, operation_material_id):
    try:
        delete_operation_material(operation_material_id)
        return JsonResponse({"ok": True})
    except (TypeError, ValueError) as e:
        return _json_error(str(e))

########################################################################################################################
"технология: анализ, нормы, калькуляция"
########################################################################################################################

"Анализ технологичности: все операции маршрутов изделия и его компонентов"
@require_http_methods(["GET"])
def api_technology_routes(request, product_id):
    try:
        rows = find_route_deep(product_id, request.GET.get("quantity", 1), request.GET.get("route_no"))
        return JsonResponse({"ok": True, "data": [_serialize_db_row(r) for r in rows]})
    except (TypeError, ValueError) as e:
        return _json_error(str(e))

"Изготавливаемые изделия без операций в расчётном маршруте"
@require_http_methods(["GET"])
def api_technology_no_route(request, product_id):
    try:
        rows = find_no_route(product_id, request.GET.get("route_no"))
        return JsonResponse({"ok": True, "data": [_serialize_db_row(r) for r in rows]})
    except (TypeError, ValueError) as e:
        return _json_error(str(e))

"Нормы материалов одной операции"
@require_http_methods(["GET"])
def api_operation_materials_norm(request, operation_id):
    try:
        rows = mr_q(operation_id, request.GET.get("quantity", 1))
        return JsonResponse({"ok": True, "data": [_serialize_db_row(r) for r in rows]})
    except (TypeError, ValueError) as e:
        return _json_error(str(e))

"Детализация маршрутной карты по операциям"
@require_http_methods(["GET"])
def api_technology_operation_report(request, product_id):
    try:
        rows = route_operations_report(product_id, request.GET.get("quantity", 1), request.GET.get("route_no"))
        return JsonResponse({"ok": True, "data": [_serialize_db_row(r) for r in rows]})
    except (TypeError, ValueError) as e:
        return _json_error(str(e))

"Сводные нормы материалов маршрута"
@require_http_methods(["GET"])
def api_technology_materials(request, product_id):
    try:
        rows = sum_mr(product_id, request.GET.get("quantity", 1), request.GET.get("route_no"))
        return JsonResponse({"ok": True, "data": [_serialize_db_row(r) for r in rows]})
    except (TypeError, ValueError) as e:
        return _json_error(str(e))

"Потребность в трудовых ресурсах. ?quantity=1000"
@require_http_methods(["GET"])
def api_technology_labor(request, product_id):
    try:
        rows = calc_labor(product_id, request.GET.get("quantity", 1), request.GET.get("route_no"))
        return JsonResponse({"ok": True, "data": [_serialize_db_row(r) for r in rows]})
    except (TypeError, ValueError) as e:
        return _json_error(str(e))

"Калькуляция себестоимости. ?quantity=1000"
@require_http_methods(["GET"])
def api_technology_cost(request, product_id):
    try:
        row = calc_cost(product_id, request.GET.get("quantity", 1), request.GET.get("route_no"))
        return JsonResponse({"ok": True, "data": _serialize_db_row(row)})
    except (TypeError, ValueError) as e:
        return _json_error(str(e))