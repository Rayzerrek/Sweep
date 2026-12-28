const std = @import("std");

pub const Entry = struct {
    class: []const u8,
    css: []const u8,
};

pub const static_entries = [_]Entry{
    // Grid & Containers
    .{ .class = "container", .css = "max-width: breakpoint;" },
    .{ .class = "container-sm", .css = "max-width: 540px+;" },
    .{ .class = "container-md", .css = "max-width: 720px+;" },
    .{ .class = "container-lg", .css = "max-width: 960px+;" },
    .{ .class = "container-xl", .css = "max-width: 1140px+;" },
    .{ .class = "container-xxl", .css = "max-width: 1320px+;" },
    .{ .class = "container-fluid", .css = "width: 100%;" },
    .{ .class = "row", .css = "display: flex; flex-wrap: wrap;" },
    .{ .class = "col", .css = "flex: 1 0 0%;" },
    .{ .class = "col-auto", .css = "flex: 0 0 auto; width: auto;" },

    // Buttons
    .{ .class = "btn", .css = "Bootstrap button base" },
    .{ .class = "btn-primary", .css = "Primary button" },
    .{ .class = "btn-secondary", .css = "Secondary button" },
    .{ .class = "btn-success", .css = "Success button" },
    .{ .class = "btn-danger", .css = "Danger button" },
    .{ .class = "btn-warning", .css = "Warning button" },
    .{ .class = "btn-info", .css = "Info button" },
    .{ .class = "btn-light", .css = "Light button" },
    .{ .class = "btn-dark", .css = "Dark button" },
    .{ .class = "btn-link", .css = "Link button" },
    .{ .class = "btn-outline-primary", .css = "Outlined primary button" },
    .{ .class = "btn-outline-secondary", .css = "Outlined secondary button" },
    .{ .class = "btn-outline-success", .css = "Outlined success button" },
    .{ .class = "btn-outline-danger", .css = "Outlined danger button" },
    .{ .class = "btn-outline-warning", .css = "Outlined warning button" },
    .{ .class = "btn-outline-info", .css = "Outlined info button" },
    .{ .class = "btn-outline-light", .css = "Outlined light button" },
    .{ .class = "btn-outline-dark", .css = "Outlined dark button" },
    .{ .class = "btn-sm", .css = "Small button" },
    .{ .class = "btn-lg", .css = "Large button" },
    .{ .class = "btn-close", .css = "Close icon button" },
    .{ .class = "btn-group", .css = "Button group container" },

    // Cards
    .{ .class = "card", .css = "Bootstrap card container" },
    .{ .class = "card-body", .css = "padding: 1rem;" },
    .{ .class = "card-header", .css = "Card header section" },
    .{ .class = "card-footer", .css = "Card footer section" },
    .{ .class = "card-title", .css = "Card heading" },
    .{ .class = "card-subtitle", .css = "Card subheading" },
    .{ .class = "card-text", .css = "Card body paragraph" },
    .{ .class = "card-link", .css = "Card action link" },
    .{ .class = "card-img-top", .css = "Top card image" },

    // Alerts & Badges
    .{ .class = "alert", .css = "Alert box" },
    .{ .class = "alert-primary", .css = "Primary alert" },
    .{ .class = "alert-secondary", .css = "Secondary alert" },
    .{ .class = "alert-success", .css = "Success alert" },
    .{ .class = "alert-danger", .css = "Danger alert" },
    .{ .class = "alert-warning", .css = "Warning alert" },
    .{ .class = "alert-info", .css = "Info alert" },
    .{ .class = "alert-dismissible", .css = "Dismissible alert" },
    .{ .class = "badge", .css = "Inline badge pill" },

    // Navigation & Navbar
    .{ .class = "navbar", .css = "Navbar container" },
    .{ .class = "navbar-expand-lg", .css = "Expand navbar at lg" },
    .{ .class = "navbar-expand-md", .css = "Expand navbar at md" },
    .{ .class = "navbar-brand", .css = "Brand logo/title" },
    .{ .class = "navbar-nav", .css = "Navbar list" },
    .{ .class = "navbar-toggler", .css = "Collapse toggle button" },
    .{ .class = "navbar-collapse", .css = "Collapsible navbar wrapper" },
    .{ .class = "nav", .css = "display: flex; flex-wrap: wrap;" },
    .{ .class = "nav-tabs", .css = "Tabbed navigation" },
    .{ .class = "nav-pills", .css = "Pill navigation" },
    .{ .class = "nav-item", .css = "Navigation list item" },
    .{ .class = "nav-link", .css = "Navigation link" },
    .{ .class = "active", .css = "Active state" },
    .{ .class = "disabled", .css = "Disabled state" },

    // Forms
    .{ .class = "form-control", .css = "Styled input/textarea" },
    .{ .class = "form-control-sm", .css = "Small form control" },
    .{ .class = "form-control-lg", .css = "Large form control" },
    .{ .class = "form-select", .css = "Styled select control" },
    .{ .class = "form-check", .css = "Checkbox/radio wrapper" },
    .{ .class = "form-check-input", .css = "Checkbox/radio input" },
    .{ .class = "form-check-label", .css = "Checkbox/radio label" },
    .{ .class = "form-switch", .css = "Toggle switch style" },
    .{ .class = "form-label", .css = "Form field label" },
    .{ .class = "form-text", .css = "Helper text under input" },
    .{ .class = "form-floating", .css = "Floating label wrapper" },
    .{ .class = "input-group", .css = "Input addon group" },
    .{ .class = "input-group-text", .css = "Input group addon text" },
    .{ .class = "is-valid", .css = "Valid form state" },
    .{ .class = "is-invalid", .css = "Invalid form state" },

    // Modals, Dropdowns, Tables, Lists, Spinners
    .{ .class = "dropdown", .css = "Dropdown wrapper" },
    .{ .class = "dropdown-toggle", .css = "Dropdown trigger" },
    .{ .class = "dropdown-menu", .css = "Dropdown menu list" },
    .{ .class = "dropdown-item", .css = "Dropdown item" },
    .{ .class = "modal", .css = "Modal dialog backdrop" },
    .{ .class = "modal-dialog", .css = "Modal dialog frame" },
    .{ .class = "modal-content", .css = "Modal card surface" },
    .{ .class = "modal-header", .css = "Modal header" },
    .{ .class = "modal-title", .css = "Modal heading" },
    .{ .class = "modal-body", .css = "Modal content area" },
    .{ .class = "modal-footer", .css = "Modal action footer" },
    .{ .class = "table", .css = "Styled table" },
    .{ .class = "table-striped", .css = "Zebra-striped rows" },
    .{ .class = "table-hover", .css = "Row hover highlight" },
    .{ .class = "table-bordered", .css = "Cell borders" },
    .{ .class = "table-responsive", .css = "Horizontal scroll table" },
    .{ .class = "list-group", .css = "List group container" },
    .{ .class = "list-group-item", .css = "List group entry" },
    .{ .class = "accordion", .css = "Accordion wrapper" },
    .{ .class = "accordion-item", .css = "Accordion section" },
    .{ .class = "accordion-header", .css = "Accordion heading" },
    .{ .class = "accordion-button", .css = "Accordion toggle button" },
    .{ .class = "accordion-body", .css = "Accordion content" },
    .{ .class = "spinner-border", .css = "Border loading spinner" },
    .{ .class = "spinner-grow", .css = "Growing loading spinner" },
    .{ .class = "progress", .css = "Progress bar track" },
    .{ .class = "progress-bar", .css = "Progress bar fill" },
    .{ .class = "toast", .css = "Toast notification" },
    .{ .class = "offcanvas", .css = "Offcanvas drawer" },
    .{ .class = "pagination", .css = "Pagination list" },
    .{ .class = "page-item", .css = "Pagination item" },
    .{ .class = "page-link", .css = "Pagination link" },
    .{ .class = "breadcrumb", .css = "Breadcrumb list" },
    .{ .class = "breadcrumb-item", .css = "Breadcrumb segment" },

    // Display & Flex utilities
    .{ .class = "d-none", .css = "display: none !important;" },
    .{ .class = "d-inline", .css = "display: inline !important;" },
    .{ .class = "d-inline-block", .css = "display: inline-block !important;" },
    .{ .class = "d-block", .css = "display: block !important;" },
    .{ .class = "d-grid", .css = "display: grid !important;" },
    .{ .class = "d-flex", .css = "display: flex !important;" },
    .{ .class = "d-inline-flex", .css = "display: inline-flex !important;" },
    .{ .class = "flex-row", .css = "flex-direction: row !important;" },
    .{ .class = "flex-column", .css = "flex-direction: column !important;" },
    .{ .class = "flex-wrap", .css = "flex-wrap: wrap !important;" },
    .{ .class = "flex-nowrap", .css = "flex-wrap: nowrap !important;" },
    .{ .class = "flex-grow-1", .css = "flex-grow: 1 !important;" },
    .{ .class = "justify-content-start", .css = "justify-content: flex-start !important;" },
    .{ .class = "justify-content-center", .css = "justify-content: center !important;" },
    .{ .class = "justify-content-end", .css = "justify-content: flex-end !important;" },
    .{ .class = "justify-content-between", .css = "justify-content: space-between !important;" },
    .{ .class = "justify-content-around", .css = "justify-content: space-around !important;" },
    .{ .class = "align-items-start", .css = "align-items: flex-start !important;" },
    .{ .class = "align-items-center", .css = "align-items: center !important;" },
    .{ .class = "align-items-end", .css = "align-items: flex-end !important;" },
    .{ .class = "align-items-stretch", .css = "align-items: stretch !important;" },

    // Sizing, Colors, Typography, Borders, Shadows
    .{ .class = "w-25", .css = "width: 25% !important;" },
    .{ .class = "w-50", .css = "width: 50% !important;" },
    .{ .class = "w-75", .css = "width: 75% !important;" },
    .{ .class = "w-100", .css = "width: 100% !important;" },
    .{ .class = "w-auto", .css = "width: auto !important;" },
    .{ .class = "h-100", .css = "height: 100% !important;" },
    .{ .class = "mw-100", .css = "max-width: 100% !important;" },
    .{ .class = "vh-100", .css = "height: 100vh !important;" },
    .{ .class = "bg-primary", .css = "background-color: var(--bs-primary);" },
    .{ .class = "bg-secondary", .css = "background-color: var(--bs-secondary);" },
    .{ .class = "bg-success", .css = "background-color: var(--bs-success);" },
    .{ .class = "bg-danger", .css = "background-color: var(--bs-danger);" },
    .{ .class = "bg-warning", .css = "background-color: var(--bs-warning);" },
    .{ .class = "bg-info", .css = "background-color: var(--bs-info);" },
    .{ .class = "bg-light", .css = "background-color: var(--bs-light);" },
    .{ .class = "bg-dark", .css = "background-color: var(--bs-dark);" },
    .{ .class = "bg-body", .css = "background-color: var(--bs-body-bg);" },
    .{ .class = "bg-transparent", .css = "background-color: transparent;" },
    .{ .class = "text-bg-primary", .css = "Primary background + contrast text" },
    .{ .class = "text-bg-dark", .css = "Dark background + contrast text" },
    .{ .class = "text-start", .css = "text-align: left !important;" },
    .{ .class = "text-center", .css = "text-align: center !important;" },
    .{ .class = "text-end", .css = "text-align: right !important;" },
    .{ .class = "text-primary", .css = "color: var(--bs-primary);" },
    .{ .class = "text-secondary", .css = "color: var(--bs-secondary);" },
    .{ .class = "text-success", .css = "color: var(--bs-success);" },
    .{ .class = "text-danger", .css = "color: var(--bs-danger);" },
    .{ .class = "text-warning", .css = "color: var(--bs-warning);" },
    .{ .class = "text-info", .css = "color: var(--bs-info);" },
    .{ .class = "text-muted", .css = "color: var(--bs-secondary-color);" },
    .{ .class = "text-white", .css = "color: #fff !important;" },
    .{ .class = "text-dark", .css = "color: var(--bs-dark);" },
    .{ .class = "text-decoration-none", .css = "text-decoration: none !important;" },
    .{ .class = "text-truncate", .css = "overflow: hidden; text-overflow: ellipsis; white-space: nowrap;" },
    .{ .class = "fw-bold", .css = "font-weight: 700 !important;" },
    .{ .class = "fw-semibold", .css = "font-weight: 600 !important;" },
    .{ .class = "fw-normal", .css = "font-weight: 400 !important;" },
    .{ .class = "fw-light", .css = "font-weight: 300 !important;" },
    .{ .class = "fst-italic", .css = "font-style: italic !important;" },
    .{ .class = "fs-1", .css = "font-size: calc(1.375rem + 1.5vw);" },
    .{ .class = "fs-2", .css = "font-size: calc(1.325rem + 0.9vw);" },
    .{ .class = "fs-3", .css = "font-size: calc(1.3rem + 0.6vw);" },
    .{ .class = "fs-4", .css = "font-size: calc(1.275rem + 0.3vw);" },
    .{ .class = "fs-5", .css = "font-size: 1.25rem;" },
    .{ .class = "fs-6", .css = "font-size: 1rem;" },
    .{ .class = "border", .css = "border: var(--bs-border-width) solid;" },
    .{ .class = "border-0", .css = "border: 0 !important;" },
    .{ .class = "rounded", .css = "border-radius: var(--bs-border-radius);" },
    .{ .class = "rounded-circle", .css = "border-radius: 50% !important;" },
    .{ .class = "rounded-pill", .css = "border-radius: var(--bs-border-radius-pill) !important;" },
    .{ .class = "shadow", .css = "box-shadow: var(--bs-box-shadow);" },
    .{ .class = "shadow-sm", .css = "box-shadow: var(--bs-box-shadow-sm);" },
    .{ .class = "shadow-lg", .css = "box-shadow: var(--bs-box-shadow-lg);" },
    .{ .class = "shadow-none", .css = "box-shadow: none !important;" },
    .{ .class = "position-relative", .css = "position: relative !important;" },
    .{ .class = "position-absolute", .css = "position: absolute !important;" },
    .{ .class = "position-fixed", .css = "position: fixed !important;" },
    .{ .class = "position-sticky", .css = "position: sticky !important;" },
    .{ .class = "overflow-hidden", .css = "overflow: hidden !important;" },
    .{ .class = "overflow-auto", .css = "overflow: auto !important;" },
    .{ .class = "visually-hidden", .css = "Screen-reader only" },
    .{ .class = "img-fluid", .css = "max-width: 100%; height: auto;" },
    .{ .class = "img-thumbnail", .css = "Thumbnail border image" },
};

const bs_spacing_prefixes = [_]struct { prefix: []const u8, prop: []const u8 }{
    .{ .prefix = "m-", .prop = "margin" },
    .{ .prefix = "mt-", .prop = "margin-top" },
    .{ .prefix = "mb-", .prop = "margin-bottom" },
    .{ .prefix = "ms-", .prop = "margin-left" },
    .{ .prefix = "me-", .prop = "margin-right" },
    .{ .prefix = "mx-", .prop = "margin-inline" },
    .{ .prefix = "my-", .prop = "margin-block" },
    .{ .prefix = "p-", .prop = "padding" },
    .{ .prefix = "pt-", .prop = "padding-top" },
    .{ .prefix = "pb-", .prop = "padding-bottom" },
    .{ .prefix = "ps-", .prop = "padding-left" },
    .{ .prefix = "pe-", .prop = "padding-right" },
    .{ .prefix = "px-", .prop = "padding-inline" },
    .{ .prefix = "py-", .prop = "padding-block" },
    .{ .prefix = "gap-", .prop = "gap" },
    .{ .prefix = "g-", .prop = "--bs-gutter" },
};

const bs_spacing_steps = [_]struct { key: []const u8, val: []const u8 }{
    .{ .key = "0", .val = "0" },
    .{ .key = "1", .val = "0.25rem" },
    .{ .key = "2", .val = "0.5rem" },
    .{ .key = "3", .val = "1rem" },
    .{ .key = "4", .val = "1.5rem" },
    .{ .key = "5", .val = "3rem" },
    .{ .key = "auto", .val = "auto" },
};

const col_breakpoints = [_][]const u8{ "", "sm-", "md-", "lg-", "xl-", "xxl-" };

pub fn collect(token: []const u8, collector: anytype) void {
    for (static_entries) |e| {
        collector.offer("Bootstrap", e.class, e.css, 12);
    }

    var label_buf: [64]u8 = undefined;
    var css_buf: [96]u8 = undefined;

    for (bs_spacing_prefixes) |sp| {
        if (token.len > 0 and !std.ascii.startsWithIgnoreCase(sp.prefix, token) and !std.ascii.startsWithIgnoreCase(token, sp.prefix)) continue;
        for (bs_spacing_steps) |step| {
            const lbl = std.fmt.bufPrint(&label_buf, "{s}{s}", .{ sp.prefix, step.key }) catch continue;
            if (!matchesSubseqCI(token, lbl)) continue;
            const css = std.fmt.bufPrint(&css_buf, "{s}: {s} !important;", .{ sp.prop, step.val }) catch continue;
            collector.offer("Bootstrap", lbl, css, 12);
        }
    }

    if (token.len == 0 or std.ascii.startsWithIgnoreCase(token, "col") or std.ascii.startsWithIgnoreCase("col-", token)) {
        for (col_breakpoints) |bp| {
            if (token.len > 4 and !std.ascii.startsWithIgnoreCase(token[4..], bp) and !std.ascii.startsWithIgnoreCase(bp, token[4..])) continue;
            var n: usize = 1;
            while (n <= 12) : (n += 1) {
                const lbl = std.fmt.bufPrint(&label_buf, "col-{s}{d}", .{ bp, n }) catch continue;
                if (!matchesSubseqCI(token, lbl)) continue;
                const css = std.fmt.bufPrint(&css_buf, "Grid {d}/12 columns", .{n}) catch continue;
                collector.offer("Bootstrap", lbl, css, 12);
            }
        }
    }
}

fn matchesSubseqCI(query: []const u8, candidate: []const u8) bool {
    if (query.len == 0) return true;
    if (query.len > candidate.len) return false;
    var qi: usize = 0;
    for (candidate) |c| {
        if (std.ascii.toLower(c) == std.ascii.toLower(query[qi])) {
            qi += 1;
            if (qi == query.len) return true;
        }
    }
    return false;
}
