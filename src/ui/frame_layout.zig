//! Share the available rows between the transcript, background jobs and child tasks.

const TaskWindow = @import("task_panel.zig").TaskWindow;
const TaskBand = @import("task_panel.zig").TaskBand;
const taskHeight = @import("task_panel.zig").taskHeight;
const BackgroundWindow = @import("jobs_panel.zig").BackgroundWindow;

pub const Regions = struct {
    body_activity_gap: usize,
    between_lists: usize,
    region_gaps: usize,
    bg_rows: usize,
    todo_rows: usize,
    todo_gap: usize,
    task_reserved: usize,
    band: TaskBand,
    task_rows: usize,
    activity_rows: usize,
    footer_rows: usize,
    body_limit: usize,
};

pub fn activityCount(task_height: usize, task_window: TaskWindow, bg: BackgroundWindow) usize {
    return @as(usize, @intFromBool(bg.total != 0)) + @intFromBool(task_height != 0 and task_window.total != 0);
}

pub fn regions(rows: usize, task_height: usize, base_reserved: usize, chrome_rows: usize, body_present: bool, task_window: TaskWindow, task_top: usize, bg: BackgroundWindow, todo_desired: usize) Regions {
    const activity_regions = activityCount(task_height, task_window, bg);
    const has_activity = activity_regions != 0 or todo_desired != 0;
    const region_budget = task_height -| base_reserved;
    // A running child's detail belongs to the same entry as its name.
    // Prefer one complete entry per region over a decorative blank.
    const child_min = if (task_height != 0 and task_window.total != 0) taskHeight(task_window.row(@min(task_top, task_window.total - 1))) else 0;
    // Keep room for live output and the other panels. A short screen
    // gets a single current step rather than a partially drawn list.
    const extra = region_budget -| (child_min + @min(2, bg.desired()));
    const todo_rows = if (extra >= todo_desired + 6) todo_desired else @min(1, todo_desired, extra);
    const spare = extra - todo_rows;
    const todo_gap: usize = @intFromBool(todo_rows != 0 and activity_regions != 0 and spare > 2);
    const body_activity_gap: usize = @intFromBool(has_activity and body_present and spare != 0);
    const between_lists: usize = @intFromBool(activity_regions == 2 and spare > body_activity_gap);
    const region_gaps = body_activity_gap + between_lists + todo_gap;
    const activity_room = region_budget - region_gaps - todo_rows;
    // When both lists overflow, leave each part of the viewport; if one
    // needs less than its share, the other can use the spare rows.
    const child_share = @min(task_window.footprint(activity_room), (activity_room + 1) / 2);
    const bg_rows = @min(bg.desired(), activity_room - child_share);
    const task_reserved = base_reserved + bg_rows + region_gaps + todo_rows;
    const band = task_window.fit(task_height -| task_reserved, task_top);
    const task_rows = band.count();
    const activity_rows = bg_rows + task_rows + region_gaps + todo_rows;
    const footer_rows = activity_rows + chrome_rows;
    const body_limit = rows -| footer_rows;
    return .{
        .body_activity_gap = body_activity_gap,
        .between_lists = between_lists,
        .region_gaps = region_gaps,
        .bg_rows = bg_rows,
        .todo_rows = todo_rows,
        .todo_gap = todo_gap,
        .task_reserved = task_reserved,
        .band = band,
        .task_rows = task_rows,
        .activity_rows = activity_rows,
        .footer_rows = footer_rows,
        .body_limit = body_limit,
    };
}
