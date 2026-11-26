-- | The build spec: a description of a package's components from
-- which buck2\/cabal.bzl creates the buck2 rules.
-- "Distribution.Client.Buck2.Write" writes the spec into the
-- @BUCK.cabal.bzl@ file.
module Distribution.Client.Buck2.Spec
  ( BuildSpec (..)
  , ComponentKind (..)
  , kindName
  , SpecComponent (..)
  , InstallInclude (..)
  , Src (..)
  , SpecDep (..)
  , SpecReexport (..)
  , SpecBuildTool (..)
  ) where

import Distribution.Client.Compat.Prelude
import Prelude ()

-- | A package's build spec: everything the generated rules are built from
-- that comes from Cabal rather than from buck2 conventions.
data BuildSpec = BuildSpec
  { specPackageName :: String
  , specPackageVersion :: String
  , specGhcOptions :: [String]
  -- ^ Supplied by the project, not the @.cabal@ file.
  , specDataDir :: FilePath
  -- ^ The package's @data-dir@, relative to its directory.
  , specDataFiles :: [FilePath]
  -- ^ Its @data-files@, as patterns, relative to 'specDataDir'.
  , specExtraSourceFiles :: [FilePath]
  -- ^ Its @extra-source-files@, as patterns, relative to its directory:
  -- what its build needs, other than its sources, which something
  -- elsewhere in the project may need too (a generator, say).
  , specComponents :: [SpecComponent]
  , specPackageSet :: Maybe String
  -- ^ The later stage that the package is of, if any (see
  -- "Distribution.Client.Buck2.LaterStage"): its dependencies are the
  -- packages of the same stage.
  }

data ComponentKind = Library | Executable | TestSuite | Benchmark
  deriving (Eq)

-- | As it appears in the spec and in messages: @library@, @executable@,
-- @test-suite@ or @benchmark@.
kindName :: ComponentKind -> String
kindName Library = "library"
kindName Executable = "executable"
kindName TestSuite = "test-suite"
kindName Benchmark = "benchmark"

-- | One component of a build spec. List fields are empty when the
-- corresponding @.cabal@ field is.
data SpecComponent = SpecComponent
  { scKind :: ComponentKind
  , scName :: String
  , scExeName :: Maybe String
  -- ^ The name of an executable, when it isn't the name of its target.
  -- ^ Also the name of the buck2 target.
  , scMainIs :: Maybe Src
  -- ^ The main module's source; not for a library.
  , scSrcs :: [(String, Src)]
  -- ^ Every other module (by module name) and its source.
  , scBootSrcs :: [(String, FilePath)]
  -- ^ The @.hs-boot@ file of each module that has one, next to its source.
  , scProvidedSources :: [(FilePath, String)]
  -- ^ The C\/C++\/Cmm\/assembler sources that don't exist, which the project
  -- provides (see 'SrcProvided'), each with the spec key of its kind
  -- (@c_sources@, say). They are not in the lists of their kind.
  , scTestArgs :: [String]
  -- ^ The project's @test-options@ for a test-suite, with template variables
  -- expanded.
  , scGhcOptions :: [String]
  , scCppOptions :: [String]
  , scLanguage :: Maybe String
  , scExtensions :: [String]
  , scExtraLibraries :: [String]
  , scLdOptions :: [String]
  -- ^ The @ld-options@, as configured: so including the other linker flags of
  -- the @pkgconfig-depends@, such as an rpath.
  , scExtraLibDirs :: [FilePath]
  -- ^ Where to look for the 'scExtraLibraries': the component's
  -- @extra-lib-dirs@, as configured, so including the directories of its
  -- @pkgconfig-depends@ (Cabal adds those at configure time).
  , scDeps :: [SpecDep]
  , scReexports :: [SpecReexport]
  -- ^ Modules a library re-exports from the library of another package (or
  -- another library of its own).
  , scHiddenModules :: [String]
  -- ^ Of a library: the modules that its package doesn't expose (Cabal's
  -- @other-modules@).
  , scBuildTools :: [SpecBuildTool]
  -- ^ The tools the component needs to be built.
  , scSpliceDepends :: Maybe [SpecDep]
  -- ^ The libraries whose code the component's Template Haskell splices
  -- run. This is Nothing if the component doesn't say which libraries they
  -- are.
  , scRunTools :: [SpecBuildTool]
  -- ^ The tools that the component needs on @PATH@ when it runs. A library
  -- has none.
  , scCSources :: [FilePath]
  , scCcOptions :: [String]
  , scCxxSources :: [FilePath]
  , scCxxOptions :: [String]
  , scCmmSources :: [FilePath]
  , scAsmSources :: [FilePath]
  , scAsmOptions :: [String]
  , scIncludeDirs :: [FilePath]
  , scExposed :: Bool
  -- ^ Of a library: whether its package is exposed (Cabal's @exposed@).
  , scIncludes :: [FilePath]
  -- ^ The headers that what is compiled against the library includes
  -- (Cabal's @includes@).
  , scInstallIncludes :: [(FilePath, InstallInclude)]
  -- ^ Of a library: the headers that its package makes available to what
  -- is compiled against it (Cabal's @install-includes@). Each is a path in
  -- the package's include directory, with where the header is. Where it is
  -- is found by "Distribution.Client.Buck2.Write".
  , scHscOptions :: [String]
  -- ^ Defines for the C compiler of @hsc2hs@, which say what the code is
  -- compiled for (GHC does this itself for Haskell code).
  , scGeneratedHeaderDirs :: [FilePath]
  -- ^ Directories, relative to the project root, where the package's
  -- @configure@ script may have generated headers (those that Cabal makes
  -- include directories: the build directory, and its version of each
  -- relative 'scIncludeDirs').
  , scDeclaredHeaders :: [FilePath]
  -- ^ The headers that the package says it has (@autogen-includes@,
  -- @install-includes@, @includes@), which may be among those it generated.
  , scGeneratedHeaders :: [(FilePath, FilePath)]
  -- ^ The headers that the package's @configure@ script generated: where
  -- each is (relative to the project root), and its path in an include
  -- directory. Found by "Distribution.Client.Buck2.Write", from
  -- 'scGeneratedHeaderDirs' and 'scDeclaredHeaders'.
  , scPkgconfig :: [String]
  }

-- | A source file of a component: either a real file in the package
-- (relative to its directory), or one generated into the package's
-- @cabal-buck2\/autogen@ directory, named by its @export_file()@ entry there
-- (see 'Distribution.Client.Buck2.Generate.AutogenFile'), or a module that
-- the package's @Setup.hs@ would have generated, which the project must
-- provide (@--enable-custom-setup@).
data Src = SrcFile FilePath | SrcAutogen String | SrcProvided

-- | Where one of a library's @install-includes@ is.
data InstallInclude
  = -- | A file of the package, relative to its directory.
    IncludeInPackage FilePath
  | -- | One of the headers that the package's @configure@ script generated
    -- ('scGeneratedHeaders').
    IncludeGenerated
  | -- | Neither: the build has to provide it.
    IncludeProvided

-- | A library a component depends on.
data SpecDep = SpecDep
  { depPackage :: String
  , depLibrary :: Maybe String
  -- ^ The sub-library, if the main library isn't the one depended on.
  }
  -- A dependency doesn't say whether the package is built by this project or
  -- is a prebuilt one: that is whether it has an entry in @packages.bzl@ (see
  -- "Distribution.Client.Buck2.Packages").

-- | A module that a library re-exports (@reexported-modules@) from a library
-- it depends on.
data SpecReexport = SpecReexport
  { reModule :: String
  , reOriginal :: String
  , reFrom :: Maybe SpecDep
  -- ^ The library of another package or of its own that has the module, or
  -- none if it is one of the library's own.
  }

-- | An executable that a component's @build-tool-depends@ needs on @PATH@.
data SpecBuildTool
  = -- | Built by this project, as the given target of the given package.
    LocalTool {toolExe :: String, toolPackage :: String}
  | -- | An already-installed binary, exported from @third-party\/haskell@.
    ExternalTool {toolExe :: String}
