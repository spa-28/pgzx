#include "postgres.h"
#include "access/tupdesc.h"
#include "access/htup_details.h"

/* Physical, one-based attribute number; dropped attributes return InvalidOid.
 * Keep native descriptor layouts and TupleDescAttr expansion out of Zig. */
bool
pgzx_tuple_attribute(TupleDesc desc, int attnum, Oid *type_oid, int32 *typmod)
{
    Form_pg_attribute attr;

    if (desc == NULL || attnum < 1 || attnum > desc->natts)
        return false;

    attr = TupleDescAttr(desc, attnum - 1);
    *type_oid = attr->attisdropped ? InvalidOid : attr->atttypid;
    *typmod = attr->atttypmod;
    return true;
}

/* Called only after pgzx_tuple_attribute validated the live attribute. */
char
pgzx_tuple_generation(TupleDesc desc, int attnum)
{
    return TupleDescAttr(desc, attnum - 1)->attgenerated;
}

/* Keep version-dependent heap_getattr macros/layouts on the native side. */
Datum
pgzx_tuple_getattr(HeapTuple tuple, TupleDesc desc, int attnum, bool *isnull)
{
    return heap_getattr(tuple, attnum, desc, isnull);
}
