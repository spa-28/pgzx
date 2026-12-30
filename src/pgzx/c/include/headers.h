// Modified by the spa-28/pgzx maintainers from xataio/pgzx.
// C API surface translated at build time (zig 0.15+: @cImport is gone).
// Kept in sync with the old src/pgzx/c.zig include list.
#include "postgres.h"

// translate-c (zig 0.15+) renders bitfield structs such as ItemIdData as
// opaque types, which breaks translated static asserts that sizeof() them.
// Drop the asserts: they are C-side self-checks, not binding API.
#undef StaticAssertDecl
#define StaticAssertDecl(condition, errmessage)

#include "postgres_ext.h"
#include "fmgr.h"
#include "utils/tuplestore.h"
#include "miscadmin.h"
// Angle include: -I list picks our PG15 shim first, whose include_next
// then resolves the real header on PG16+.
#include <varatt.h>
#include "access/reloptions.h"
#include "access/tsmapi.h"
#include "access/xact.h"
#include "commands/event_trigger.h"
#include "commands/trigger.h"
#include "catalog/binary_upgrade.h"
#include "catalog/catalog.h"
#include "catalog/catversion.h"
#include "catalog/dependency.h"
#include "catalog/genbki.h"
#include "catalog/heap.h"
#include "catalog/index.h"
#include "catalog/indexing.h"
#include "catalog/namespace.h"
#include "catalog/objectaccess.h"
#include "catalog/objectaddress.h"
#include "catalog/partition.h"
#include "catalog/pg_aggregate.h"
#include "catalog/pg_am.h"
#include "catalog/pg_amop.h"
#include "catalog/pg_amproc.h"
#include "catalog/pg_attrdef.h"
#include "catalog/pg_attribute.h"
#include "catalog/pg_auth_members.h"
#include "catalog/pg_authid.h"
#include "catalog/pg_cast.h"
#include "catalog/pg_class.h"
#include "catalog/pg_collation.h"
#include "catalog/pg_constraint.h"
#include "catalog/pg_control.h"
#include "catalog/pg_conversion.h"
#include "catalog/pg_database.h"
#include "catalog/pg_db_role_setting.h"
#include "catalog/pg_default_acl.h"
#include "catalog/pg_depend.h"
#include "catalog/pg_description.h"
#include "catalog/pg_enum.h"
#include "catalog/pg_event_trigger.h"
#include "catalog/pg_extension.h"
#include "catalog/pg_foreign_data_wrapper.h"
#include "catalog/pg_foreign_server.h"
#include "catalog/pg_foreign_table.h"
#include "catalog/pg_index.h"
#include "catalog/pg_inherits.h"
#include "catalog/pg_init_privs.h"
#include "catalog/pg_language.h"
#include "catalog/pg_largeobject.h"
#include "catalog/pg_largeobject_metadata.h"
#include "catalog/pg_namespace.h"
#include "catalog/pg_opclass.h"
#include "catalog/pg_operator.h"
#include "catalog/pg_opfamily.h"
#include "catalog/pg_parameter_acl.h"
#include "catalog/pg_partitioned_table.h"
#include "catalog/pg_policy.h"
#include "catalog/pg_proc.h"
#include "catalog/pg_publication.h"
#include "catalog/pg_publication_namespace.h"
#include "catalog/pg_publication_rel.h"
#include "catalog/pg_range.h"
#include "catalog/pg_replication_origin.h"
#include "catalog/pg_rewrite.h"
#include "catalog/pg_seclabel.h"
#include "catalog/pg_sequence.h"
#include "catalog/pg_shdepend.h"
#include "catalog/pg_shdescription.h"
#include "catalog/pg_shseclabel.h"
#include "catalog/pg_statistic.h"
#include "catalog/pg_statistic_ext.h"
#include "catalog/pg_statistic_ext_data.h"
#include "catalog/pg_subscription.h"
#include "catalog/pg_subscription_rel.h"
#include "catalog/pg_tablespace.h"
#include "catalog/pg_transform.h"
#include "catalog/pg_trigger.h"
#include "catalog/pg_ts_config.h"
#include "catalog/pg_ts_config_map.h"
#include "catalog/pg_ts_dict.h"
#include "catalog/pg_ts_parser.h"
#include "catalog/pg_ts_template.h"
#include "catalog/pg_type.h"
#include "catalog/pg_user_mapping.h"
#include "catalog/storage.h"
#include "catalog/storage_xlog.h"
#include "catalog/toasting.h"
#include "commands/defrem.h"
#include "foreign/foreign.h"
#include "foreign/fdwapi.h"
#include "executor/spi.h"
#include "executor/executor.h"
#include "windowapi.h"
#include "lib/ilist.h"
#include "nodes/bitmapset.h"
#include "nodes/execnodes.h"
#include "nodes/extensible.h"
#include "nodes/lockoptions.h"
#if PG_VERSION_NUM >= 160000
#include "nodes/miscnodes.h"
#include "nodes/multibitmapset.h"
#endif
#include "nodes/makefuncs.h"
#include "nodes/memnodes.h"
#include "nodes/nodeFuncs.h"
#include "nodes/nodes.h"
#include "nodes/params.h"
#include "nodes/parsenodes.h"
#include "nodes/pathnodes.h"
#include "nodes/pg_list.h"
#include "nodes/plannodes.h"
#include "nodes/primnodes.h"
#include "nodes/print.h"
#if PG_VERSION_NUM >= 160000
#include "nodes/queryjumble.h"
#else
#include "utils/queryjumble.h"
#endif
#include "nodes/readfuncs.h"
#include "nodes/replnodes.h"
#include "nodes/subscripting.h"
#include "nodes/supportnodes.h"
#include "nodes/tidbitmap.h"
#include "nodes/value.h"
#include "optimizer/appendinfo.h"
#include "optimizer/clauses.h"
#include "optimizer/cost.h"
#include "optimizer/geqo.h"
#include "optimizer/geqo_copy.h"
#include "optimizer/geqo_gene.h"
#include "optimizer/geqo_misc.h"
#include "optimizer/geqo_mutation.h"
#include "optimizer/geqo_pool.h"
#include "optimizer/geqo_random.h"
#include "optimizer/geqo_recombination.h"
#include "optimizer/geqo_selection.h"
#include "optimizer/inherit.h"
#include "optimizer/joininfo.h"
#include "optimizer/optimizer.h"
#include "optimizer/orclauses.h"
#include "optimizer/paramassign.h"
#include "optimizer/pathnode.h"
#include "optimizer/paths.h"
#include "optimizer/placeholder.h"
#include "optimizer/plancat.h"
#include "optimizer/planmain.h"
#include "optimizer/planner.h"
#include "optimizer/prep.h"
#include "optimizer/restrictinfo.h"
#include "optimizer/subselect.h"
#include "optimizer/tlist.h"
#include "parser/parser.h"
#include "parser/parse_utilcmd.h"
#include "postmaster/bgworker.h"
#include "postmaster/interrupt.h"
#include "port.h"
#include "commands/extension.h"
#include "commands/dbcommands.h"
#include "lib/stringinfo.h"
#include "storage/ipc.h"
#include "storage/proc.h"
#include "storage/latch.h"
#include "storage/lwlock.h"
#include "storage/pg_shmem.h"
#include "storage/shmem.h"
#include "storage/spin.h"
#include "utils/array.h"
#include "utils/builtins.h"
#include "utils/datum.h"
#include "utils/hsearch.h"
#include "utils/datetime.h"
#include "utils/date.h"
#include "utils/guc.h"
#if PG_VERSION_NUM >= 160000
#include "utils/guc_hooks.h"
#endif
#include "utils/guc_tables.h"
#include "utils/memutils.h"
#include "utils/pg_rusage.h"
#include "utils/resowner.h"
#include "utils/timestamp.h"
#include "utils/wait_event.h"
#include "utils/jsonb.h"
#include "utils/inet.h"
#include "utils/syscache.h"
#include "utils/lsyscache.h"
#include "utils/varlena.h"
#include "utils/regproc.h"
#include "utils/queryenvironment.h"
#include "tcop/cmdtag.h"
#include "tcop/dest.h"
#include "tcop/pquery.h"
#include "tcop/tcopprot.h"
#include "tcop/utility.h"
// libpq support
#include "libpq-fe.h"
#include "libpq-events.h"
#include "libpq/libpq-be.h"
#include "libpqsrv.h"

/* Minimal funcapi.h declarations, verified against PostgreSQL 15-19.
 * Including the whole header makes translate-c synthesize an `args` method
 * for extract_variadic_args, colliding with FunctionCallInfo's flexible array.
 * No backend structs or version-dependent layouts are duplicated here. */
#ifndef FUNCAPI_H
typedef enum TypeFuncClass
{
    TYPEFUNC_SCALAR,
    TYPEFUNC_COMPOSITE,
    TYPEFUNC_COMPOSITE_DOMAIN,
    TYPEFUNC_RECORD,
    TYPEFUNC_OTHER
} TypeFuncClass;
extern TypeFuncClass get_call_result_type(FunctionCallInfo fcinfo,
                                         Oid *resultTypeId,
                                         TupleDesc *resultTupleDesc);
#define MAT_SRF_USE_EXPECTED_DESC 0x01
#define MAT_SRF_BLESS 0x02
/* bits32 in PG15-18 is a typedef of uint32; PG19 uses uint32 directly. */
extern void InitMaterializedSRF(FunctionCallInfo fcinfo, uint32 flags);
#endif

/* SDK-derived bounds, before any command tag name lookup. */
extern bool pgzx_command_tag_valid(CommandTag tag);

/* Group memory for checked mutable aggregate roles, never serial/deserial. */
extern MemoryContext pgzx_aggregate_context(FunctionCallInfo fcinfo);
extern MemoryContext pgzx_window_context(FunctionCallInfo fcinfo);

/* Native ValuePerCall protocol, without exposing FuncCallContext to translate-c. */
extern bool pgzx_stream_check(FunctionCallInfo fcinfo);
extern MemoryContext pgzx_stream_init(FunctionCallInfo fcinfo, void **state);
extern void pgzx_stream_store(FunctionCallInfo fcinfo, void *state);
extern void pgzx_stream_step(FunctionCallInfo fcinfo, bool done);
extern TupleDesc pgzx_tuple_copy(TupleDesc desc);
extern Datum pgzx_tuple_form(TupleDesc desc, const Datum *values,
                             const bool *nulls);

/* Physical one-based attribute access. False means absent (outputs unchanged);
 * a dropped attribute is present but returns InvalidOid. No allocation/errors. */
extern bool pgzx_tuple_attribute(TupleDesc desc, int attnum,
                                 Oid *type_oid, int32 *typmod);
/* Native composite descriptor validation and record deformation/formation.
 * Lookup references are released on every success and ERROR path. */
extern bool pgzx_composite_validate(Oid oid, int count, const char *const *names,
                                    const Oid *oids);
extern bool pgzx_composite_deform(Datum value, Oid oid, int count, Datum *values,
                                  bool *nulls);
extern Datum pgzx_composite_form(Oid oid, int count, const Datum *values,
                                 const bool *nulls);
/* Native attgenerated marker of a validated, live attribute. */
extern char pgzx_tuple_generation(TupleDesc desc, int attnum);
extern Datum pgzx_tuple_getattr(HeapTuple tuple, TupleDesc desc, int attnum,
                                bool *isnull);

/* Read and build the variable-length inet/cidr representation without
 * exporting the version-specific macro expansion to Zig. */
extern bool pgzx_network_decode(const void *source, unsigned char *family,
                                unsigned char *bits, unsigned char address[16]);
extern void *pgzx_network_encode(unsigned char family, unsigned char bits,
                                 const unsigned char address[16]);

/* Exact, qualified catalog identity and native enum I/O. InvalidOid means
 * absent, undefined, wrong category/layout, or wrong extension membership. */
extern Oid pgzx_named_type(const char *schema, const char *extension,
                           const char *name, char category);
extern Oid pgzx_named_array_type(Oid element);
extern bool pgzx_custom_storage(Oid oid, int16 length, char alignment);
extern char *pgzx_enum_label(Datum value);
extern Datum pgzx_enum_value(Oid oid, const char *label);

/* Typed wrappers avoid signed/size_t arithmetic in translated array macros. */
static inline int *pgzx_array_lower_bounds(ArrayType *array)
{
    return ARR_LBOUND(array);
}

static inline Size pgzx_array_overhead(int ndims, int nelems, bool hasnulls)
{
    return hasnulls ? ARR_OVERHEAD_WITHNULLS(ndims, nelems) : ARR_OVERHEAD_NONULLS(ndims);
}

static inline Size pgzx_array_data_offset(ArrayType *array)
{
    return ARR_DATA_OFFSET(array);
}
