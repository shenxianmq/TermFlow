import Foundation

public enum ThemeCatalog {
    public static let all: [TerminalTheme] = [
        TerminalTheme(
            id: "termflow-midnight",
            name: "Termius Midnight",
            isDark: true,
            backgroundHex: "#141729",
            foregroundHex: "#F0F4F8",
            cursorHex: "#F0F4F8",
            selectionHex: "#687086",
            accentHex: "#2091F6",
            ansiPaletteHex: [
                "#1D2033", "#F25E61", "#21B568", "#F8AA4B",
                "#2091F6", "#AF5FFF", "#49A3F2", "#D5DBE8",
                "#5A5E73", "#FF7B7E", "#00D67A", "#FFC168",
                "#58ADF8", "#C88CFF", "#74C0FC", "#FFFFFF"
            ]
        ),
        TerminalTheme(
            id: "dracula",
            name: "Dracula",
            isDark: true,
            backgroundHex: "#282A36",
            foregroundHex: "#F8F8F2",
            cursorHex: "#F8F8F2",
            selectionHex: "#626680",
            accentHex: "#BD93F9",
            ansiPaletteHex: [
                "#21222C", "#FF5555", "#50FA7B", "#F1FA8C",
                "#BD93F9", "#FF79C6", "#8BE9FD", "#F8F8F2",
                "#6272A4", "#FF6E6E", "#69FF94", "#FFFFA5",
                "#D6ACFF", "#FF92DF", "#A4FFFF", "#FFFFFF"
            ]
        ),
        TerminalTheme(
            id: "tokyo-night",
            name: "Tokyo Night",
            isDark: true,
            backgroundHex: "#16161E",
            foregroundHex: "#C0CAF5",
            cursorHex: "#C0CAF5",
            selectionHex: "#4E5E8A",
            accentHex: "#7AA2F7",
            ansiPaletteHex: [
                "#15161E", "#F7768E", "#9ECE6A", "#E0AF68",
                "#7AA2F7", "#BB9AF7", "#7DCFFF", "#A9B1D6",
                "#414868", "#F7768E", "#9ECE6A", "#E0AF68",
                "#7AA2F7", "#BB9AF7", "#7DCFFF", "#C0CAF5"
            ]
        ),
        TerminalTheme(
            id: "catppuccin-mocha",
            name: "Catppuccin Mocha",
            isDark: true,
            backgroundHex: "#1E1E2E",
            foregroundHex: "#CDD6F4",
            cursorHex: "#F5E0DC",
            selectionHex: "#626682",
            accentHex: "#89B4FA",
            ansiPaletteHex: [
                "#45475A", "#F38BA8", "#A6E3A1", "#F9E2AF",
                "#89B4FA", "#F5C2E7", "#94E2D5", "#BAC2DE",
                "#585B70", "#F38BA8", "#A6E3A1", "#F9E2AF",
                "#89B4FA", "#F5C2E7", "#94E2D5", "#A6ADC8"
            ]
        ),
        TerminalTheme(
            id: "nord",
            name: "Nord",
            isDark: true,
            backgroundHex: "#2E3440",
            foregroundHex: "#D8DEE9",
            cursorHex: "#D8DEE9",
            selectionHex: "#5E6B82",
            accentHex: "#88C0D0",
            ansiPaletteHex: [
                "#3B4252", "#BF616A", "#A3BE8C", "#EBCB8B",
                "#81A1C1", "#B48EAD", "#88C0D0", "#E5E9F0",
                "#4C566A", "#BF616A", "#A3BE8C", "#EBCB8B",
                "#81A1C1", "#B48EAD", "#8FBCBB", "#ECEFF4"
            ]
        ),
        TerminalTheme(
            id: "solarized-dark",
            name: "Solarized Dark",
            isDark: true,
            backgroundHex: "#002B36",
            foregroundHex: "#839496",
            cursorHex: "#93A1A1",
            selectionHex: "#3A6E7D",
            accentHex: "#268BD2",
            ansiPaletteHex: [
                "#073642", "#DC322F", "#859900", "#B58900",
                "#268BD2", "#D33682", "#2AA198", "#EEE8D5",
                "#002B36", "#CB4B16", "#586E75", "#657B83",
                "#839496", "#6C71C4", "#93A1A1", "#FDF6E3"
            ]
        ),
        TerminalTheme(
            id: "clean-light",
            name: "Clean Light",
            isDark: false,
            backgroundHex: "#EDF1F2",
            foregroundHex: "#141729",
            cursorHex: "#141729",
            selectionHex: "#B5D5FF",
            accentHex: "#2091F6",
            ansiPaletteHex: [
                "#141729", "#DC2626", "#16A34A", "#CA8A04",
                "#2091F6", "#9333EA", "#0891B2", "#798C94",
                "#475569", "#EF4444", "#21B568", "#EAB308",
                "#58ADF8", "#A855F7", "#06B6D4", "#0F172A"
            ]
        )
    ]

    public static func theme(id: String) -> TerminalTheme {
        all.first(where: { $0.id == id }) ?? all[0]
    }
}
