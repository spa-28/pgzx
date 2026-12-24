#include "postgres.h"
#include "access/tupdesc.h"
#include "access/htup_details.h"
#include "funcapi.h"
#include "utils/typcache.h"

/* Lookup pins never escape a shim, including on backend ERROR. */
bool
pgzx_composite_validate(Oid oid, int count, const char *const *names,
                        const Oid *oids)
{
    TupleDesc desc = lookup_rowtype_tupdesc(oid, -1);
    bool valid = true;

    PG_TRY();
    {
        if (desc->natts != count || desc->tdtypeid != oid)
            valid = false;
        else
            for (int i = 0; i < count; ++i)
            {
                Form_pg_attribute attr = TupleDescAttr(desc, i);
                if (attr->attisdropped || attr->atttypmod != -1 ||
                    attr->atttypid != oids[i] ||
                    strcmp(NameStr(attr->attname), names[i]) != 0)
                {
                    valid = false;
                    break;
                }
            }
    }
    PG_FINALLY();
    {
        ReleaseTupleDesc(desc);
    }
    PG_END_TRY();
    return valid;
}

bool
pgzx_composite_deform(Datum value, Oid oid, int count, Datum *values,
                      bool *nulls)
{
    TupleDesc desc = lookup_rowtype_tupdesc(oid, -1);
    bool valid = false;

    PG_TRY();
    {
        /* Ordinary detoast, including the native PG19 datum/version handling.
         * The caller owns any detoasted allocation for the decoded lifetime. */
        HeapTupleHeader header = DatumGetHeapTupleHeader(value);
        if (HeapTupleHeaderGetTypeId(header) == oid && desc->natts == count &&
            HeapTupleHeaderGetNatts(header) <= count)
        {
            HeapTupleData tuple;
            tuple.t_len = HeapTupleHeaderGetDatumLength(header);
            ItemPointerSetInvalid(&tuple.t_self);
            tuple.t_tableOid = InvalidOid;
            tuple.t_data = header;
            /* Let PostgreSQL supply missing fields in old physical tuples. */
            heap_deform_tuple(&tuple, desc, values, nulls);
            valid = true;
        }
    }
    PG_FINALLY();
    {
        ReleaseTupleDesc(desc);
    }
    PG_END_TRY();
    return valid;
}

Datum
pgzx_composite_form(Oid oid, int count, const Datum *values, const bool *nulls)
{
    TupleDesc desc = lookup_rowtype_tupdesc(oid, -1);
    Datum result = (Datum) 0;

    PG_TRY();
    {
        if (desc->natts == count)
        {
            HeapTuple tuple = heap_form_tuple(desc, (Datum *) values,
                                              (bool *) nulls);
            result = HeapTupleGetDatum(tuple);
        }
    }
    PG_FINALLY();
    {
        ReleaseTupleDesc(desc);
    }
    PG_END_TRY();
    return result;
}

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
