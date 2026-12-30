const options = @import("ddl_options");
const script = @import("pgzx").sql.ddl.render(options.name, @import("declarations").items);

comptime {
    // The verification pass may compare every byte of the generated script.
    @setEvalBranchQuota(1000 + script.len);
    if (options.verify and !@import("std").mem.eql(u8, script, @embedFile("generated_sql")))
        @compileError("pgzx.sql.ddl: TargetMetadataMismatch");
}

export const pgzx_sql_bytes: [script.len]u8 linksection(".pgzx_sql") = script[0..script.len].*;
