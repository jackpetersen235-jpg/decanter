import Foundation

/// The DirectX 12 engine: the free Sikarugir build of Wine 10 with Apple's D3DMetal beside it.
///
/// Decanter's own engine draws DirectX 10/11 with DXMT, which has no DirectX 12, so a game such as
/// Red Dead Redemption 2 can't open on it. D3DMetal can draw it, but Apple's licence doesn't let
/// Decanter hand it out, so this engine is never downloaded or offered: it is used only where
/// somebody put it in `Paths.directX12EngineRoot` by hand (docs/DIRECTX12.md has the recipe).
///
/// Unlike the Online and Legacy engines it is a DIFFERENT Wine, not a copy of the tuned one. A
/// Windows setup made with one must never be opened with the other, so a bottle can't be switched
/// onto or off it (`AppModel.setEngineProfile`).
enum DirectX12Engine {

    /// The DirectX DLLs that must be Wine's own for the game, because those are the ones that pass
    /// the work to D3DMetal. DXMT's copies, which every other bottle gets, crash a DirectX 12 game.
    static let gameDLLs = ["d3d11", "dxgi", "d3d10core", "d3d12", "d3d12core"]

    static func isEngine(_ installation: WineInstallation) -> Bool {
        installation.binDirectory.standardizedFileURL.path
            == Paths.directX12EngineBin.standardizedFileURL.path
    }

    /// Where this build of Wine finds Apple's layer (for the game), DXMT (for Rockstar's launcher,
    /// whose windows stay blank on D3DMetal) and its support libraries.
    static func environment(libraries: URL = Paths.directX12EngineLibraries) -> [String: String] {
        let renderers = libraries.appendingPathComponent("renderer", isDirectory: true).path
        return [
            "CX_APPLEGPTK_LIBD3DSHARED_PATH": renderers + "/d3dmetal/external/libd3dshared.dylib",
            "WINEDLLPATH_D3DMETAL": renderers + "/d3dmetal/wine",
            "WINEDLLPATH_DXMT": renderers + "/dxmt/wine",
            "DYLD_FALLBACK_LIBRARY_PATH": libraries.path + "/Frameworks:/usr/lib",
        ]
    }
}
