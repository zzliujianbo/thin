test "status summary recognizes literal exec setup but cannot reveal hidden or ambiguous commands" {
    const raw = "cd /tmp/project\nset -a; . /tmp/env; set +a\nexec /bin/java -Dexample=1";
    try std.testing.expectEqualStrings("java …", summary(raw, Command.from(raw)).slice());
    try std.testing.expectEqualStrings("[command hidden]", summary(raw, Command.from("[command hidden]")).slice());
    for ([_][]const u8{ "echo 'exec java'", "cd '/a; exec foo'; run", "cd /tmp; exec java | tee output", "set -a; exec $RUNTIME", "exec -a wrapper java", "exec 3>&1", "exec java\nother" }) |input| {
        try std.testing.expectEqualStrings(Command.from(input).slice(), summary(input, Command.from(input)).slice());
    }
    const argument: [502]u8 = @splat('a');
    const clipped_pipeline = "exec java " ++ &argument ++ " | other";
    try std.testing.expectEqualDeep(Command.from(clipped_pipeline), summary(clipped_pipeline, Command.from(clipped_pipeline)));
    const padding: [506]u8 = @splat('a');
    const cutoff = "cd " ++ &padding ++ "; exec java";
    try std.testing.expectEqualStrings(Command.from(cutoff).slice(), summary(cutoff, Command.from(cutoff)).slice());
}

test "command clips valid UTF-8 and removes controls" {
    const command = Command.from("one\n\x1b[31m\xc2\x85two");
    try std.testing.expectEqualStrings("one  [31m two", command.slice());
    var long: [514]u8 = @splat('a');
    @memcpy(long[511..514], "€");
    const clipped = Command.from(&long);
    try std.testing.expectEqual(@as(usize, 511), clipped.slice().len);
    try std.testing.expect(std.unicode.utf8ValidateSlice(clipped.slice()));
}
