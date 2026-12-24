const pgzx = @import("pgzx");
comptime {
    @setEvalBranchQuota(1000000);
    if (@import("fixture").poison) @compileError("generator imported backend root");
    pgzx.PG_MODULE_MAGIC();
    pgzx.sql.ddl.register(@import("declarations.zig").items);
}
