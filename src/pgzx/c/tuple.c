#include "postgres.h"
#include "access/tupdesc.h"
#include "access/htup_details.h"
#include "funcapi.h"
#include "executor/nodeAgg.h"
#include "utils/typcache.h"
#include "utils/memutils.h"
#include "tcop/cmdtag.h"

/* cmdtaglist.h is intentionally re-includable; newer SDKs have no NEXTTAG. */
enum {
    PGZX_COMMAND_TAG_COUNT = 0
#define PG_CMDTAG(tag, name, evtrgok, rwrok, rowcnt) +1
#include "tcop/cmdtaglist.h"
#undef PG_CMDTAG
};

bool
pgzx_command_tag_valid(CommandTag tag)
{
    return tag > CMDTAG_UNKNOWN && tag < PGZX_COMMAND_TAG_COUNT;
}

/* Only mutable aggregate roles request group storage. Serial/deserial calls
 * need not have curaggcontext, and must never reach AggCheckCallContext's
 * out-context dereference. Keep executor layout checks on the native side. */
MemoryContext
pgzx_aggregate_context(FunctionCallInfo fcinfo)
{
    AggState *agg;
    MemoryContext context;

    if (fcinfo->context == NULL || !IsA(fcinfo->context, AggState))
        return NULL;
    agg = (AggState *) fcinfo->context;
    if (agg->curaggcontext == NULL ||
        agg->curaggcontext->ecxt_per_tuple_memory == NULL)
        return NULL;
    if (AggCheckCallContext(fcinfo, &context) != AGG_CONTEXT_AGGREGATE)
        return NULL;
    return context;
}

/* WindowAgg is not AggState. Only checked mutable window roles ask for its
 * executor-owned context; PostgreSQL alone resets it on inverse restart. */
MemoryContext
pgzx_window_context(FunctionCallInfo fcinfo)
{
    MemoryContext context = NULL;

    if (fcinfo->context == NULL || !IsA(fcinfo->context, WindowAggState))
        return NULL;
    if (AggCheckCallContext(fcinfo, &context) != AGG_CONTEXT_WINDOW)
        return NULL;
    return context;
}

/* Check the native tags before casting; scalar target lists have no desc. */
bool
pgzx_stream_check(FunctionCallInfo fcinfo)
{
    ReturnSetInfo *rs;

    if (fcinfo->resultinfo == NULL || !IsA(fcinfo->resultinfo, ReturnSetInfo))
        return false;
    rs = (ReturnSetInfo *) fcinfo->resultinfo;
    return rs->econtext != NULL && IsA(rs->econtext, ExprContext) &&
        rs->econtext->ecxt_per_query_memory != NULL &&
        MemoryContextIsValid(rs->econtext->ecxt_per_query_memory) &&
        (rs->allowedModes & SFRM_ValuePerCall) != 0;
}

MemoryContext
pgzx_stream_init(FunctionCallInfo fcinfo, void **state)
{
    FuncCallContext *ctx = SRF_IS_FIRSTCALL() ?
        init_MultiFuncCall(fcinfo) : per_MultiFuncCall(fcinfo);

    *state = ctx->user_fctx;
    return ctx->multi_call_memory_ctx;
}

void
pgzx_stream_store(FunctionCallInfo fcinfo, void *state)
{
    per_MultiFuncCall(fcinfo)->user_fctx = state;
}

void
pgzx_stream_step(FunctionCallInfo fcinfo, bool done)
{
    FuncCallContext *ctx = per_MultiFuncCall(fcinfo);
    ReturnSetInfo *rs = (ReturnSetInfo *) fcinfo->resultinfo;

    rs->returnMode = SFRM_ValuePerCall;
    if (done)
    {
        end_MultiFuncCall(fcinfo, ctx);
        rs->isDone = ExprEndResult;
    }
    else
    {
        ctx->call_cntr++;
        rs->isDone = ExprMultipleResult;
    }
}

/* Caller selects the lifetime context; keep native blessing/macros in C. */
TupleDesc
pgzx_tuple_copy(TupleDesc desc)
{
    return BlessTupleDesc(CreateTupleDescCopy(desc));
}

Datum
pgzx_tuple_form(TupleDesc desc, const Datum *values, const bool *nulls)
{
    return HeapTupleGetDatum(heap_form_tuple(desc, (Datum *) values,
                                            (bool *) nulls));
}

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
