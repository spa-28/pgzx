#include "postgres.h"
#include "access/htup_details.h"
#include "catalog/dependency.h"
#include "catalog/namespace.h"
#include "catalog/pg_extension.h"
#include "catalog/pg_type.h"
#include "commands/extension.h"
#include "utils/builtins.h"
#include "utils/lsyscache.h"
#include "utils/syscache.h"

/* No pin is held across another fallible catalog operation. EXTENSIONOID is
 * available throughout PG15-19 (get_extension_schema is not). */
Oid
pgzx_named_type(const char *schema, const char *extension, const char *name,
                char category)
{
    Oid owner = InvalidOid;
    Oid namespace;
    Oid oid;
    HeapTuple tuple;
    Form_pg_type type;
    bool valid;

    if (extension != NULL)
    {
        owner = get_extension_oid(extension, true);
        if (!OidIsValid(owner))
            return InvalidOid;
        tuple = SearchSysCache1(EXTENSIONOID, ObjectIdGetDatum(owner));
        if (!HeapTupleIsValid(tuple))
            return InvalidOid;
        namespace = ((Form_pg_extension) GETSTRUCT(tuple))->extnamespace;
        ReleaseSysCache(tuple);
    }
    else
        namespace = get_namespace_oid(schema, true);
    if (!OidIsValid(namespace))
        return InvalidOid;

    tuple = SearchSysCache2(TYPENAMENSP, CStringGetDatum(name),
                            ObjectIdGetDatum(namespace));
    if (!HeapTupleIsValid(tuple))
        return InvalidOid;
    type = (Form_pg_type) GETSTRUCT(tuple);
    oid = type->oid;
    valid = type->typisdefined && type->typtype == category;
    /* The enum codec passes a by-value Oid to PostgreSQL enum I/O. Validate
     * physical layout as well as category before any Datum, including NULL. */
    if (category == TYPTYPE_ENUM)
        valid = valid && type->typcategory == TYPCATEGORY_ENUM &&
            type->typlen == sizeof(Oid) && type->typbyval &&
            type->typalign == TYPALIGN_INT;
    ReleaseSysCache(tuple);
    if (!valid || (OidIsValid(owner) &&
                   getExtensionOfObject(TypeRelationId, oid) != owner))
        return InvalidOid;
    return oid;
}

/* Never expose custom bytes until the complete declared layout is checked. */
bool
pgzx_custom_storage(Oid oid, int16 length, char alignment)
{
    HeapTuple tuple;
    Form_pg_type type;
    bool valid;

    if ((length != -1 && length <= 0) ||
        (alignment != TYPALIGN_CHAR && alignment != TYPALIGN_SHORT &&
         alignment != TYPALIGN_INT && alignment != TYPALIGN_DOUBLE) ||
        (length == -1 && alignment != TYPALIGN_INT && alignment != TYPALIGN_DOUBLE))
        return false;
    tuple = SearchSysCache1(TYPEOID, ObjectIdGetDatum(oid));
    if (!HeapTupleIsValid(tuple))
        return false;
    type = (Form_pg_type) GETSTRUCT(tuple);
    valid = type->typisdefined && type->typtype == TYPTYPE_BASE &&
        !type->typbyval && type->typlen == length && type->typalign == alignment;
    ReleaseSysCache(tuple);
    return valid;
}

Oid
pgzx_named_array_type(Oid element)
{
    Oid oid = get_array_type(element);
    HeapTuple tuple;
    Form_pg_type type;
    bool valid;

    if (!OidIsValid(oid))
        return InvalidOid;
    tuple = SearchSysCache1(TYPEOID, ObjectIdGetDatum(oid));
    if (!HeapTupleIsValid(tuple))
        return InvalidOid;
    type = (Form_pg_type) GETSTRUCT(tuple);
    valid = type->typisdefined && type->typtype == TYPTYPE_BASE &&
        type->typcategory == TYPCATEGORY_ARRAY && type->typelem == element &&
        type->typlen == -1 && !type->typbyval;
    ReleaseSysCache(tuple);
    return valid ? oid : InvalidOid;
}

char *
pgzx_enum_label(Datum value)
{
    return DatumGetCString(DirectFunctionCall1(enum_out, value));
}

Datum
pgzx_enum_value(Oid oid, const char *label)
{
    return DirectFunctionCall2(enum_in, CStringGetDatum(label), ObjectIdGetDatum(oid));
}
