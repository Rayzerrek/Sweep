const std = @import("std");

pub const Entry = struct {
    class: []const u8,
    css: []const u8,
    kind: u8 = 12,
};

pub const static_entries = [_]Entry{
    // Display & Box
    .{ .class = "block", .css = "display: block;" },
    .{ .class = "inline-block", .css = "display: inline-block;" },
    .{ .class = "inline", .css = "display: inline;" },
    .{ .class = "flex", .css = "display: flex;" },
    .{ .class = "inline-flex", .css = "display: inline-flex;" },
    .{ .class = "grid", .css = "display: grid;" },
    .{ .class = "inline-grid", .css = "display: inline-grid;" },
    .{ .class = "contents", .css = "display: contents;" },
    .{ .class = "hidden", .css = "display: none;" },
    .{ .class = "table", .css = "display: table;" },
    .{ .class = "box-border", .css = "box-sizing: border-box;" },
    .{ .class = "box-content", .css = "box-sizing: content-box;" },

    // Position
    .{ .class = "static", .css = "position: static;" },
    .{ .class = "fixed", .css = "position: fixed;" },
    .{ .class = "absolute", .css = "position: absolute;" },
    .{ .class = "relative", .css = "position: relative;" },
    .{ .class = "sticky", .css = "position: sticky;" },

    // Flexbox & Grid
    .{ .class = "flex-row", .css = "flex-direction: row;" },
    .{ .class = "flex-row-reverse", .css = "flex-direction: row-reverse;" },
    .{ .class = "flex-col", .css = "flex-direction: column;" },
    .{ .class = "flex-col-reverse", .css = "flex-direction: column-reverse;" },
    .{ .class = "flex-wrap", .css = "flex-wrap: wrap;" },
    .{ .class = "flex-wrap-reverse", .css = "flex-wrap: wrap-reverse;" },
    .{ .class = "flex-nowrap", .css = "flex-wrap: nowrap;" },
    .{ .class = "flex-1", .css = "flex: 1 1 0%;" },
    .{ .class = "flex-auto", .css = "flex: 1 1 auto;" },
    .{ .class = "flex-initial", .css = "flex: 0 1 auto;" },
    .{ .class = "flex-none", .css = "flex: none;" },
    .{ .class = "grow", .css = "flex-grow: 1;" },
    .{ .class = "grow-0", .css = "flex-grow: 0;" },
    .{ .class = "shrink", .css = "flex-shrink: 1;" },
    .{ .class = "shrink-0", .css = "flex-shrink: 0;" },
    .{ .class = "items-start", .css = "align-items: flex-start;" },
    .{ .class = "items-end", .css = "align-items: flex-end;" },
    .{ .class = "items-center", .css = "align-items: center;" },
    .{ .class = "items-baseline", .css = "align-items: baseline;" },
    .{ .class = "items-stretch", .css = "align-items: stretch;" },
    .{ .class = "justify-start", .css = "justify-content: flex-start;" },
    .{ .class = "justify-end", .css = "justify-content: flex-end;" },
    .{ .class = "justify-center", .css = "justify-content: center;" },
    .{ .class = "justify-between", .css = "justify-content: space-between;" },
    .{ .class = "justify-around", .css = "justify-content: space-around;" },
    .{ .class = "justify-evenly", .css = "justify-content: space-evenly;" },
    .{ .class = "place-items-center", .css = "place-items: center;" },
    .{ .class = "place-content-center", .css = "place-content: center;" },
    .{ .class = "self-auto", .css = "align-self: auto;" },
    .{ .class = "self-start", .css = "align-self: flex-start;" },
    .{ .class = "self-end", .css = "align-self: flex-end;" },
    .{ .class = "self-center", .css = "align-self: center;" },
    .{ .class = "self-stretch", .css = "align-self: stretch;" },
    .{ .class = "grid-cols-1", .css = "grid-template-columns: repeat(1, minmax(0, 1fr));" },
    .{ .class = "grid-cols-2", .css = "grid-template-columns: repeat(2, minmax(0, 1fr));" },
    .{ .class = "grid-cols-3", .css = "grid-template-columns: repeat(3, minmax(0, 1fr));" },
    .{ .class = "grid-cols-4", .css = "grid-template-columns: repeat(4, minmax(0, 1fr));" },
    .{ .class = "grid-cols-6", .css = "grid-template-columns: repeat(6, minmax(0, 1fr));" },
    .{ .class = "grid-cols-12", .css = "grid-template-columns: repeat(12, minmax(0, 1fr));" },
    .{ .class = "grid-cols-none", .css = "grid-template-columns: none;" },
    .{ .class = "col-span-full", .css = "grid-column: 1 / -1;" },
    .{ .class = "col-span-2", .css = "grid-column: span 2 / span 2;" },
    .{ .class = "col-span-3", .css = "grid-column: span 3 / span 3;" },
    .{ .class = "col-span-4", .css = "grid-column: span 4 / span 4;" },
    .{ .class = "col-span-6", .css = "grid-column: span 6 / span 6;" },

    // Container & Aspect
    .{ .class = "container", .css = "width: 100%; max-width: breakpoint;" },
    .{ .class = "mx-auto", .css = "margin-inline: auto;" },
    .{ .class = "aspect-auto", .css = "aspect-ratio: auto;" },
    .{ .class = "aspect-square", .css = "aspect-ratio: 1 / 1;" },
    .{ .class = "aspect-video", .css = "aspect-ratio: 16 / 9;" },

    // Overflow & Visibility
    .{ .class = "overflow-auto", .css = "overflow: auto;" },
    .{ .class = "overflow-hidden", .css = "overflow: hidden;" },
    .{ .class = "overflow-clip", .css = "overflow: clip;" },
    .{ .class = "overflow-visible", .css = "overflow: visible;" },
    .{ .class = "overflow-scroll", .css = "overflow: scroll;" },
    .{ .class = "overflow-x-auto", .css = "overflow-x: auto;" },
    .{ .class = "overflow-y-auto", .css = "overflow-y: auto;" },
    .{ .class = "overflow-x-hidden", .css = "overflow-x: hidden;" },
    .{ .class = "overflow-y-hidden", .css = "overflow-y: hidden;" },
    .{ .class = "visible", .css = "visibility: visible;" },
    .{ .class = "invisible", .css = "visibility: hidden;" },
    .{ .class = "sr-only", .css = "position: absolute; width: 1px; height: 1px; overflow: hidden;" },

    // Typography
    .{ .class = "font-sans", .css = "font-family: ui-sans-serif, system-ui, sans-serif;" },
    .{ .class = "font-serif", .css = "font-family: ui-serif, Georgia, serif;" },
    .{ .class = "font-mono", .css = "font-family: ui-monospace, SFMono-Regular, monospace;" },
    .{ .class = "text-xs", .css = "font-size: 0.75rem; line-height: 1rem;" },
    .{ .class = "text-sm", .css = "font-size: 0.875rem; line-height: 1.25rem;" },
    .{ .class = "text-base", .css = "font-size: 1rem; line-height: 1.5rem;" },
    .{ .class = "text-lg", .css = "font-size: 1.125rem; line-height: 1.75rem;" },
    .{ .class = "text-xl", .css = "font-size: 1.25rem; line-height: 1.75rem;" },
    .{ .class = "text-2xl", .css = "font-size: 1.5rem; line-height: 2rem;" },
    .{ .class = "text-3xl", .css = "font-size: 1.875rem; line-height: 2.25rem;" },
    .{ .class = "text-4xl", .css = "font-size: 2.25rem; line-height: 2.5rem;" },
    .{ .class = "text-5xl", .css = "font-size: 3rem; line-height: 1;" },
    .{ .class = "font-thin", .css = "font-weight: 100;" },
    .{ .class = "font-light", .css = "font-weight: 300;" },
    .{ .class = "font-normal", .css = "font-weight: 400;" },
    .{ .class = "font-medium", .css = "font-weight: 500;" },
    .{ .class = "font-semibold", .css = "font-weight: 600;" },
    .{ .class = "font-bold", .css = "font-weight: 700;" },
    .{ .class = "font-extrabold", .css = "font-weight: 800;" },
    .{ .class = "italic", .css = "font-style: italic;" },
    .{ .class = "not-italic", .css = "font-style: normal;" },
    .{ .class = "tabular-nums", .css = "font-variant-numeric: tabular-nums;" },
    .{ .class = "leading-none", .css = "line-height: 1;" },
    .{ .class = "leading-tight", .css = "line-height: 1.25;" },
    .{ .class = "leading-snug", .css = "line-height: 1.375;" },
    .{ .class = "leading-normal", .css = "line-height: 1.5;" },
    .{ .class = "leading-relaxed", .css = "line-height: 1.625;" },
    .{ .class = "leading-loose", .css = "line-height: 2;" },
    .{ .class = "tracking-tighter", .css = "letter-spacing: -0.05em;" },
    .{ .class = "tracking-tight", .css = "letter-spacing: -0.025em;" },
    .{ .class = "tracking-normal", .css = "letter-spacing: 0em;" },
    .{ .class = "tracking-wide", .css = "letter-spacing: 0.025em;" },
    .{ .class = "tracking-wider", .css = "letter-spacing: 0.05em;" },
    .{ .class = "text-left", .css = "text-align: left;" },
    .{ .class = "text-center", .css = "text-align: center;" },
    .{ .class = "text-right", .css = "text-align: right;" },
    .{ .class = "text-justify", .css = "text-align: justify;" },
    .{ .class = "underline", .css = "text-decoration-line: underline;" },
    .{ .class = "line-through", .css = "text-decoration-line: line-through;" },
    .{ .class = "no-underline", .css = "text-decoration-line: none;" },
    .{ .class = "uppercase", .css = "text-transform: uppercase;" },
    .{ .class = "lowercase", .css = "text-transform: lowercase;" },
    .{ .class = "capitalize", .css = "text-transform: capitalize;" },
    .{ .class = "normal-case", .css = "text-transform: none;" },
    .{ .class = "truncate", .css = "overflow: hidden; text-overflow: ellipsis; white-space: nowrap;" },
    .{ .class = "whitespace-nowrap", .css = "white-space: nowrap;" },
    .{ .class = "whitespace-pre", .css = "white-space: pre;" },
    .{ .class = "whitespace-pre-wrap", .css = "white-space: pre-wrap;" },
    .{ .class = "break-words", .css = "overflow-wrap: break-word;" },
    .{ .class = "break-all", .css = "word-break: break-all;" },
    .{ .class = "antialiased", .css = "-webkit-font-smoothing: antialiased;" },

    // Borders & Radius
    .{ .class = "rounded-none", .css = "border-radius: 0px;" },
    .{ .class = "rounded-sm", .css = "border-radius: 0.125rem;" },
    .{ .class = "rounded", .css = "border-radius: 0.25rem;" },
    .{ .class = "rounded-md", .css = "border-radius: 0.375rem;" },
    .{ .class = "rounded-lg", .css = "border-radius: 0.5rem;" },
    .{ .class = "rounded-xl", .css = "border-radius: 0.75rem;" },
    .{ .class = "rounded-2xl", .css = "border-radius: 1rem;" },
    .{ .class = "rounded-3xl", .css = "border-radius: 1.5rem;" },
    .{ .class = "rounded-full", .css = "border-radius: 9999px;" },
    .{ .class = "border", .css = "border-width: 1px;" },
    .{ .class = "border-0", .css = "border-width: 0px;" },
    .{ .class = "border-2", .css = "border-width: 2px;" },
    .{ .class = "border-4", .css = "border-width: 4px;" },
    .{ .class = "border-t", .css = "border-top-width: 1px;" },
    .{ .class = "border-r", .css = "border-right-width: 1px;" },
    .{ .class = "border-b", .css = "border-bottom-width: 1px;" },
    .{ .class = "border-l", .css = "border-left-width: 1px;" },
    .{ .class = "border-solid", .css = "border-style: solid;" },
    .{ .class = "border-dashed", .css = "border-style: dashed;" },
    .{ .class = "border-dotted", .css = "border-style: dotted;" },
    .{ .class = "border-none", .css = "border-style: none;" },
    .{ .class = "divide-y", .css = "border-top-width: 1px;" },
    .{ .class = "divide-x", .css = "border-left-width: 1px;" },

    // Shadows, Rings, Backdrop & Effects
    .{ .class = "shadow-sm", .css = "box-shadow: 0 1px 2px 0 rgb(0 0 0 / 0.05);" },
    .{ .class = "shadow", .css = "box-shadow: 0 1px 3px 0 rgb(0 0 0 / 0.1);" },
    .{ .class = "shadow-md", .css = "box-shadow: 0 4px 6px -1px rgb(0 0 0 / 0.1);" },
    .{ .class = "shadow-lg", .css = "box-shadow: 0 10px 15px -3px rgb(0 0 0 / 0.1);" },
    .{ .class = "shadow-xl", .css = "box-shadow: 0 20px 25px -5px rgb(0 0 0 / 0.1);" },
    .{ .class = "shadow-2xl", .css = "box-shadow: 0 25px 50px -12px rgb(0 0 0 / 0.25);" },
    .{ .class = "shadow-inner", .css = "box-shadow: inset 0 2px 4px 0 rgb(0 0 0 / 0.05);" },
    .{ .class = "shadow-none", .css = "box-shadow: 0 0 #0000;" },
    .{ .class = "ring-1", .css = "box-shadow: 0 0 0 1px var(--tw-ring-color);" },
    .{ .class = "ring-2", .css = "box-shadow: 0 0 0 2px var(--tw-ring-color);" },
    .{ .class = "ring-0", .css = "box-shadow: 0 0 0 0px var(--tw-ring-color);" },
    .{ .class = "outline-none", .css = "outline: 2px solid transparent; outline-offset: 2px;" },
    .{ .class = "backdrop-blur-sm", .css = "backdrop-filter: blur(4px);" },
    .{ .class = "backdrop-blur", .css = "backdrop-filter: blur(8px);" },
    .{ .class = "backdrop-blur-md", .css = "backdrop-filter: blur(12px);" },
    .{ .class = "backdrop-blur-lg", .css = "backdrop-filter: blur(16px);" },
    .{ .class = "blur-sm", .css = "filter: blur(4px);" },
    .{ .class = "blur", .css = "filter: blur(8px);" },

    // Transitions & Animations
    .{ .class = "transition", .css = "transition-property: color, background-color, border-color, opacity, box-shadow, transform; transition-duration: 150ms;" },
    .{ .class = "transition-all", .css = "transition-property: all; transition-duration: 150ms;" },
    .{ .class = "transition-colors", .css = "transition-property: color, background-color, border-color; transition-duration: 150ms;" },
    .{ .class = "transition-opacity", .css = "transition-property: opacity; transition-duration: 150ms;" },
    .{ .class = "transition-transform", .css = "transition-property: transform; transition-duration: 150ms;" },
    .{ .class = "duration-75", .css = "transition-duration: 75ms;" },
    .{ .class = "duration-150", .css = "transition-duration: 150ms;" },
    .{ .class = "duration-200", .css = "transition-duration: 200ms;" },
    .{ .class = "duration-300", .css = "transition-duration: 300ms;" },
    .{ .class = "duration-500", .css = "transition-duration: 500ms;" },
    .{ .class = "ease-in", .css = "transition-timing-function: cubic-bezier(0.4, 0, 1, 1);" },
    .{ .class = "ease-out", .css = "transition-timing-function: cubic-bezier(0, 0, 0.2, 1);" },
    .{ .class = "ease-in-out", .css = "transition-timing-function: cubic-bezier(0.4, 0, 0.2, 1);" },
    .{ .class = "animate-spin", .css = "animation: spin 1s linear infinite;" },
    .{ .class = "animate-pulse", .css = "animation: pulse 2s cubic-bezier(0.4, 0, 0.6, 1) infinite;" },
    .{ .class = "animate-bounce", .css = "animation: bounce 1s infinite;" },

    // Interactivity & Cursor
    .{ .class = "cursor-pointer", .css = "cursor: pointer;" },
    .{ .class = "cursor-default", .css = "cursor: default;" },
    .{ .class = "cursor-not-allowed", .css = "cursor: not-allowed;" },
    .{ .class = "select-none", .css = "user-select: none;" },
    .{ .class = "select-text", .css = "user-select: text;" },
    .{ .class = "select-all", .css = "user-select: all;" },
    .{ .class = "pointer-events-none", .css = "pointer-events: none;" },
    .{ .class = "pointer-events-auto", .css = "pointer-events: auto;" },

    // Z-index & Opacity
    .{ .class = "z-0", .css = "z-index: 0;" },
    .{ .class = "z-10", .css = "z-index: 10;" },
    .{ .class = "z-20", .css = "z-index: 20;" },
    .{ .class = "z-30", .css = "z-index: 30;" },
    .{ .class = "z-40", .css = "z-index: 40;" },
    .{ .class = "z-50", .css = "z-index: 50;" },
    .{ .class = "z-auto", .css = "z-index: auto;" },
    .{ .class = "opacity-0", .css = "opacity: 0;" },
    .{ .class = "opacity-25", .css = "opacity: 0.25;" },
    .{ .class = "opacity-50", .css = "opacity: 0.5;" },
    .{ .class = "opacity-75", .css = "opacity: 0.75;" },
    .{ .class = "opacity-90", .css = "opacity: 0.9;" },
    .{ .class = "opacity-100", .css = "opacity: 1;" },

    // Object fit & Image
    .{ .class = "object-cover", .css = "object-fit: cover;" },
    .{ .class = "object-contain", .css = "object-fit: contain;" },
    .{ .class = "object-center", .css = "object-position: center;" },
};

const SpacingPrefix = struct {
    prefix: []const u8,
    prop: []const u8,
};

const spacing_prefixes = [_]SpacingPrefix{
    .{ .prefix = "p-", .prop = "padding" },
    .{ .prefix = "px-", .prop = "padding-inline" },
    .{ .prefix = "py-", .prop = "padding-block" },
    .{ .prefix = "pt-", .prop = "padding-top" },
    .{ .prefix = "pr-", .prop = "padding-right" },
    .{ .prefix = "pb-", .prop = "padding-bottom" },
    .{ .prefix = "pl-", .prop = "padding-left" },
    .{ .prefix = "ps-", .prop = "padding-inline-start" },
    .{ .prefix = "pe-", .prop = "padding-inline-end" },
    .{ .prefix = "m-", .prop = "margin" },
    .{ .prefix = "mx-", .prop = "margin-inline" },
    .{ .prefix = "my-", .prop = "margin-block" },
    .{ .prefix = "mt-", .prop = "margin-top" },
    .{ .prefix = "mr-", .prop = "margin-right" },
    .{ .prefix = "mb-", .prop = "margin-bottom" },
    .{ .prefix = "ml-", .prop = "margin-left" },
    .{ .prefix = "ms-", .prop = "margin-inline-start" },
    .{ .prefix = "me-", .prop = "margin-inline-end" },
    .{ .prefix = "gap-", .prop = "gap" },
    .{ .prefix = "gap-x-", .prop = "column-gap" },
    .{ .prefix = "gap-y-", .prop = "row-gap" },
    .{ .prefix = "space-x-", .prop = "column-gap" },
    .{ .prefix = "space-y-", .prop = "row-gap" },
    .{ .prefix = "w-", .prop = "width" },
    .{ .prefix = "h-", .prop = "height" },
    .{ .prefix = "size-", .prop = "width / height" },
    .{ .prefix = "min-w-", .prop = "min-width" },
    .{ .prefix = "max-w-", .prop = "max-width" },
    .{ .prefix = "min-h-", .prop = "min-height" },
    .{ .prefix = "max-h-", .prop = "max-height" },
    .{ .prefix = "top-", .prop = "top" },
    .{ .prefix = "right-", .prop = "right" },
    .{ .prefix = "bottom-", .prop = "bottom" },
    .{ .prefix = "left-", .prop = "left" },
    .{ .prefix = "inset-", .prop = "inset" },
};

const SpacingStep = struct {
    key: []const u8,
    val: []const u8,
};

const spacing_steps = [_]SpacingStep{
    .{ .key = "0", .val = "0px" },
    .{ .key = "px", .val = "1px" },
    .{ .key = "0.5", .val = "0.125rem /* 2px */" },
    .{ .key = "1", .val = "0.25rem /* 4px */" },
    .{ .key = "1.5", .val = "0.375rem /* 6px */" },
    .{ .key = "2", .val = "0.5rem /* 8px */" },
    .{ .key = "2.5", .val = "0.625rem /* 10px */" },
    .{ .key = "3", .val = "0.75rem /* 12px */" },
    .{ .key = "3.5", .val = "0.875rem /* 14px */" },
    .{ .key = "4", .val = "1rem /* 16px */" },
    .{ .key = "5", .val = "1.25rem /* 20px */" },
    .{ .key = "6", .val = "1.5rem /* 24px */" },
    .{ .key = "7", .val = "1.75rem /* 28px */" },
    .{ .key = "8", .val = "2rem /* 32px */" },
    .{ .key = "9", .val = "2.25rem /* 36px */" },
    .{ .key = "10", .val = "2.5rem /* 40px */" },
    .{ .key = "11", .val = "2.75rem /* 44px */" },
    .{ .key = "12", .val = "3rem /* 48px */" },
    .{ .key = "14", .val = "3.5rem /* 56px */" },
    .{ .key = "16", .val = "4rem /* 64px */" },
    .{ .key = "20", .val = "5rem /* 80px */" },
    .{ .key = "24", .val = "6rem /* 96px */" },
    .{ .key = "32", .val = "8rem /* 128px */" },
    .{ .key = "40", .val = "10rem /* 160px */" },
    .{ .key = "48", .val = "12rem /* 192px */" },
    .{ .key = "56", .val = "14rem /* 224px */" },
    .{ .key = "64", .val = "16rem /* 256px */" },
    .{ .key = "72", .val = "18rem /* 288px */" },
    .{ .key = "80", .val = "20rem /* 320px */" },
    .{ .key = "96", .val = "24rem /* 384px */" },
    .{ .key = "auto", .val = "auto" },
    .{ .key = "full", .val = "100%" },
    .{ .key = "screen", .val = "100vw / 100vh" },
    .{ .key = "fit", .val = "fit-content" },
    .{ .key = "min", .val = "min-content" },
    .{ .key = "max", .val = "max-content" },
    .{ .key = "1/2", .val = "50%" },
    .{ .key = "1/3", .val = "33.333333%" },
    .{ .key = "2/3", .val = "66.666667%" },
    .{ .key = "1/4", .val = "25%" },
    .{ .key = "3/4", .val = "75%" },
};

const ColorPrefix = struct {
    prefix: []const u8,
    prop: []const u8,
};

const color_prefixes = [_]ColorPrefix{
    .{ .prefix = "bg-", .prop = "background-color" },
    .{ .prefix = "text-", .prop = "color" },
    .{ .prefix = "border-", .prop = "border-color" },
    .{ .prefix = "ring-", .prop = "--tw-ring-color" },
    .{ .prefix = "fill-", .prop = "fill" },
    .{ .prefix = "stroke-", .prop = "stroke" },
    .{ .prefix = "from-", .prop = "--tw-gradient-from" },
    .{ .prefix = "via-", .prop = "--tw-gradient-via" },
    .{ .prefix = "to-", .prop = "--tw-gradient-to" },
    .{ .prefix = "accent-", .prop = "accent-color" },
    .{ .prefix = "outline-", .prop = "outline-color" },
    .{ .prefix = "divide-", .prop = "border-color" },
    .{ .prefix = "shadow-", .prop = "--tw-shadow-color" },
    .{ .prefix = "decoration-", .prop = "text-decoration-color" },
};

const Palette = struct {
    name: []const u8,
    hex_500: []const u8,
    hex_600: []const u8,
    hex_900: []const u8,
};

const palettes = [_]Palette{
    .{ .name = "slate", .hex_500 = "#64748b", .hex_600 = "#475569", .hex_900 = "#0f172a" },
    .{ .name = "gray", .hex_500 = "#6b7280", .hex_600 = "#4b5563", .hex_900 = "#111827" },
    .{ .name = "zinc", .hex_500 = "#71717a", .hex_600 = "#52525b", .hex_900 = "#18181b" },
    .{ .name = "neutral", .hex_500 = "#737373", .hex_600 = "#525252", .hex_900 = "#171717" },
    .{ .name = "stone", .hex_500 = "#78716c", .hex_600 = "#57534e", .hex_900 = "#1c1917" },
    .{ .name = "red", .hex_500 = "#ef4444", .hex_600 = "#dc2626", .hex_900 = "#7f1d1d" },
    .{ .name = "orange", .hex_500 = "#f97316", .hex_600 = "#ea580c", .hex_900 = "#7c2d12" },
    .{ .name = "amber", .hex_500 = "#f59e0b", .hex_600 = "#d97706", .hex_900 = "#78350f" },
    .{ .name = "yellow", .hex_500 = "#eab308", .hex_600 = "#ca8a04", .hex_900 = "#713f12" },
    .{ .name = "lime", .hex_500 = "#84cc16", .hex_600 = "#65a30d", .hex_900 = "#365314" },
    .{ .name = "green", .hex_500 = "#22c55e", .hex_600 = "#16a34a", .hex_900 = "#14532d" },
    .{ .name = "emerald", .hex_500 = "#10b981", .hex_600 = "#059669", .hex_900 = "#064e3b" },
    .{ .name = "teal", .hex_500 = "#14b8a6", .hex_600 = "#0d9488", .hex_900 = "#134e4a" },
    .{ .name = "cyan", .hex_500 = "#06b6d4", .hex_600 = "#0891b2", .hex_900 = "#164e63" },
    .{ .name = "sky", .hex_500 = "#0ea5e9", .hex_600 = "#0284c7", .hex_900 = "#0c4a6e" },
    .{ .name = "blue", .hex_500 = "#3b82f6", .hex_600 = "#2563eb", .hex_900 = "#1e3a8a" },
    .{ .name = "indigo", .hex_500 = "#6366f1", .hex_600 = "#4f46e5", .hex_900 = "#312e81" },
    .{ .name = "violet", .hex_500 = "#8b5cf6", .hex_600 = "#7c3aed", .hex_900 = "#4c1d95" },
    .{ .name = "purple", .hex_500 = "#a855f7", .hex_600 = "#9333ea", .hex_900 = "#581c87" },
    .{ .name = "fuchsia", .hex_500 = "#d946ef", .hex_600 = "#c026d3", .hex_900 = "#701a75" },
    .{ .name = "pink", .hex_500 = "#ec4899", .hex_600 = "#db2777", .hex_900 = "#831843" },
    .{ .name = "rose", .hex_500 = "#f43f5e", .hex_600 = "#e11d48", .hex_900 = "#881337" },
};

const shades = [_][]const u8{ "50", "100", "200", "300", "400", "500", "600", "700", "800", "900", "950" };

const special_colors = [_]struct { name: []const u8, val: []const u8 }{
    .{ .name = "white", .val = "#ffffff" },
    .{ .name = "black", .val = "#000000" },
    .{ .name = "transparent", .val = "transparent" },
    .{ .name = "current", .val = "currentColor" },
    .{ .name = "inherit", .val = "inherit" },
};

const variants = [_]Entry{
    .{ .class = "hover:", .css = "&:hover", .kind = 14 },
    .{ .class = "focus:", .css = "&:focus", .kind = 14 },
    .{ .class = "focus-visible:", .css = "&:focus-visible", .kind = 14 },
    .{ .class = "active:", .css = "&:active", .kind = 14 },
    .{ .class = "disabled:", .css = "&:disabled", .kind = 14 },
    .{ .class = "group-hover:", .css = ".group:hover &", .kind = 14 },
    .{ .class = "peer-focus:", .css = ".peer:focus ~ &", .kind = 14 },
    .{ .class = "dark:", .css = "@media (prefers-color-scheme: dark) / .dark", .kind = 14 },
    .{ .class = "sm:", .css = "@media (min-width: 640px)", .kind = 14 },
    .{ .class = "md:", .css = "@media (min-width: 768px)", .kind = 14 },
    .{ .class = "lg:", .css = "@media (min-width: 1024px)", .kind = 14 },
    .{ .class = "xl:", .css = "@media (min-width: 1280px)", .kind = 14 },
    .{ .class = "2xl:", .css = "@media (min-width: 1536px)", .kind = 14 },
    .{ .class = "first:", .css = "&:first-child", .kind = 14 },
    .{ .class = "last:", .css = "&:last-child", .kind = 14 },
    .{ .class = "odd:", .css = "&:nth-child(odd)", .kind = 14 },
    .{ .class = "even:", .css = "&:nth-child(even)", .kind = 14 },
    .{ .class = "before:", .css = "&::before", .kind = 14 },
    .{ .class = "after:", .css = "&::after", .kind = 14 },
    .{ .class = "placeholder:", .css = "&::placeholder", .kind = 14 },
};

pub fn collect(token: []const u8, collector: anytype) void {
    const colon = std.mem.lastIndexOfScalar(u8, token, ':');
    const variant_prefix = if (colon) |c| token[0 .. c + 1] else "";
    const base_query = if (colon) |c| token[c + 1 ..] else token;

    // 1. Variant prefixes (supports stacked prefixes like `sm:hov` -> `sm:hover:`).
    var label_buf: [96]u8 = undefined;
    if (base_query.len > 0) {
        for (variants) |v| {
            if (variant_prefix.len > 0 and std.mem.indexOf(u8, variant_prefix, v.class) != null) continue;
            const lbl = joinVariant(&label_buf, variant_prefix, v.class) orelse continue;
            collector.offer("Tailwind", lbl, v.css, v.kind);
        }
    }

    // 2. Static utilities (prefixed with any typed variants like `hover:`).
    for (static_entries) |e| {
        const lbl = joinVariant(&label_buf, variant_prefix, e.class) orelse continue;
        collector.offer("Tailwind", lbl, e.css, e.kind);
    }

    // 3. Parametric spacing/sizing utilities: only expand prefixes relevant to `base_query`
    // to keep typing latency sub-millisecond.
    var css_buf: [128]u8 = undefined;
    for (spacing_prefixes) |sp| {
        if (!prefixRelevant(base_query, sp.prefix)) continue;
        const dash_pos = std.mem.indexOfScalar(u8, base_query, '-');
        for (spacing_steps) |step| {
            // When user hasn't typed `-` yet, only show the most common stops.
            if (dash_pos == null and !isPopularSpacing(step.key)) continue;
            const lbl = joinVariant2(&label_buf, variant_prefix, sp.prefix, step.key) orelse continue;
            if (!matchesSubseqCI(token, lbl)) continue;
            const css = std.fmt.bufPrint(&css_buf, "{s}: {s};", .{ sp.prop, step.val }) catch continue;
            collector.offer("Tailwind", lbl, css, 12);
        }
    }

    // 4. Parametric color utilities (`bg-blue-500`, `text-slate-900`, `border-white`, etc.).
    for (color_prefixes) |cp| {
        if (!prefixRelevant(base_query, cp.prefix)) continue;
        const after_prefix = if (base_query.len > cp.prefix.len and std.ascii.startsWithIgnoreCase(base_query, cp.prefix))
            base_query[cp.prefix.len..]
        else
            "";

        for (special_colors) |sc| {
            const lbl = joinVariant2(&label_buf, variant_prefix, cp.prefix, sc.name) orelse continue;
            if (!matchesSubseqCI(token, lbl)) continue;
            const css = std.fmt.bufPrint(&css_buf, "{s}: {s};", .{ cp.prop, sc.val }) catch continue;
            collector.offer("Tailwind", lbl, css, 12);
        }

        const color_dash = std.mem.indexOfScalar(u8, after_prefix, '-');
        for (palettes) |pal| {
            // If user already typed `bg-blue-` or `bg-bl`, filter palettes eagerly.
            if (color_dash) |cd| {
                if (!std.ascii.eqlIgnoreCase(after_prefix[0..cd], pal.name)) continue;
                for (shades) |sh| {
                    const lbl = joinVariant3(&label_buf, variant_prefix, cp.prefix, pal.name, "-", sh) orelse continue;
                    if (!matchesSubseqCI(token, lbl)) continue;
                    const hex = shadeHexHint(pal, sh);
                    const css = if (hex.len > 0)
                        std.fmt.bufPrint(&css_buf, "{s}: {s};", .{ cp.prop, hex }) catch continue
                    else
                        std.fmt.bufPrint(&css_buf, "{s}: {s}-{s};", .{ cp.prop, pal.name, sh }) catch continue;
                    collector.offer("Tailwind", lbl, css, 12);
                }
            } else {
                if (after_prefix.len > 0 and !std.ascii.startsWithIgnoreCase(pal.name, after_prefix)) continue;
                const show_shades: []const []const u8 = if (after_prefix.len >= 2)
                    &.{ "500", "600", "400", "700", "100", "900" }
                else
                    &.{ "500", "600" };
                for (show_shades) |sh| {
                    const lbl = joinVariant3(&label_buf, variant_prefix, cp.prefix, pal.name, "-", sh) orelse continue;
                    if (!matchesSubseqCI(token, lbl)) continue;
                    const hex = shadeHexHint(pal, sh);
                    const css = if (hex.len > 0)
                        std.fmt.bufPrint(&css_buf, "{s}: {s};", .{ cp.prop, hex }) catch continue
                    else
                        std.fmt.bufPrint(&css_buf, "{s}: {s}-{s};", .{ cp.prop, pal.name, sh }) catch continue;
                    collector.offer("Tailwind", lbl, css, 12);
                }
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

fn shadeHexHint(pal: Palette, sh: []const u8) []const u8 {
    if (std.mem.eql(u8, sh, "500")) return pal.hex_500;
    if (std.mem.eql(u8, sh, "600")) return pal.hex_600;
    if (std.mem.eql(u8, sh, "900")) return pal.hex_900;
    return "";
}

fn isPopularSpacing(key: []const u8) bool {
    return std.mem.eql(u8, key, "0") or
        std.mem.eql(u8, key, "1") or
        std.mem.eql(u8, key, "2") or
        std.mem.eql(u8, key, "4") or
        std.mem.eql(u8, key, "6") or
        std.mem.eql(u8, key, "8") or
        std.mem.eql(u8, key, "full");
}

fn prefixRelevant(query: []const u8, pfx: []const u8) bool {
    if (query.len == 0) {
        return std.mem.eql(u8, pfx, "p-") or std.mem.eql(u8, pfx, "m-") or
            std.mem.eql(u8, pfx, "w-") or std.mem.eql(u8, pfx, "h-") or
            std.mem.eql(u8, pfx, "gap-") or std.mem.eql(u8, pfx, "bg-") or
            std.mem.eql(u8, pfx, "text-");
    }
    if (query.len <= pfx.len) {
        return std.ascii.startsWithIgnoreCase(pfx, query);
    }
    return std.ascii.startsWithIgnoreCase(query, pfx);
}

fn joinVariant(buf: *[96]u8, v: []const u8, a: []const u8) ?[]const u8 {
    if (v.len == 0) return a;
    if (v.len + a.len > buf.len) return null;
    @memcpy(buf[0..v.len], v);
    @memcpy(buf[v.len..][0..a.len], a);
    return buf[0 .. v.len + a.len];
}

fn joinVariant2(buf: *[96]u8, v: []const u8, a: []const u8, b: []const u8) ?[]const u8 {
    if (v.len + a.len + b.len > buf.len) return null;
    var p: usize = 0;
    @memcpy(buf[p..][0..v.len], v);
    p += v.len;
    @memcpy(buf[p..][0..a.len], a);
    p += a.len;
    @memcpy(buf[p..][0..b.len], b);
    p += b.len;
    return buf[0..p];
}

fn joinVariant3(buf: *[96]u8, v: []const u8, a: []const u8, b: []const u8, c: []const u8, d: []const u8) ?[]const u8 {
    const total = v.len + a.len + b.len + c.len + d.len;
    if (total > buf.len) return null;
    var p: usize = 0;
    for ([_][]const u8{ v, a, b, c, d }) |seg| {
        @memcpy(buf[p..][0..seg.len], seg);
        p += seg.len;
    }
    return buf[0..p];
}
