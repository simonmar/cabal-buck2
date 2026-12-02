-- | Generate all the info that buck2 needs to build the components of
-- a package, as a pure function from the 'PackageDescription', what
-- configuring its components produced, and a few other things.
--
-- The buck2 build spec is described by the data types in
-- "Distribution.Client.Buck2.Spec", and will be emitted into
-- @BUCK.cabal.bzl@ and interpreted by @buck2@ to produce the final
-- build targets (the interpreter is @buck2/cabal.bzl@). It's done
-- this way rather than emitting targets directly so that a custom
-- @BUCK@ file can override or customise the targets.
--
-- Here we also collect the autogen files that each component needs. Cabal
-- generated most of them, such as @cabal_macros.h@ and @Paths_<pkg>.hs@,
-- when it configured the component.
--
-- All the content we generate here will be written to files later in
-- "Distribution.Client.Buck2.Write".
module Distribution.Client.Buck2.Generate
  ( LocalPackageIndex
  , LocalPackage (..)
  , AutogenFile (..)
  , PackageTargets (..)
  , generatePackageTargets
  , sourceCandidates
  , libTargetName
  ) where

import Distribution.Client.Compat.Prelude
import Prelude ()

import System.FilePath (isRelative, makeRelative, normalise, replaceExtension, (<.>), (</>))

import Data.Either (fromLeft)
import qualified Data.Map as Map
import qualified Data.Set as Set
import qualified Data.Text as T

import qualified Distribution.Compat.NonEmptySet as NES
import Distribution.Compiler (CompilerFlavor (GHC))
import qualified Distribution.ModuleName as ModuleName
import Distribution.Package (packageName, packageVersion)
import Distribution.PackageDescription
  ( Benchmark (benchmarkBuildInfo, benchmarkInterface, benchmarkName)
  , BenchmarkInterface (..)
  , BuildInfo
  , Executable (buildInfo, exeName, modulePath)
  , ForeignLib (foreignLibBuildInfo)
  , Library (exposedModules, libBuildInfo, libName)
  , LibraryName (..)
  , PackageDescription
  , TestSuite (testBuildInfo, testInterface, testName)
  , TestSuiteInterface (..)
  , buildToolDepends
  , customFieldsBI
  , asmOptions
  , asmSources
  , autogenModules
  , cSources
  , cmmSources
  , jsSources
  , cppOptions
  , ccOptions
  , cxxOptions
  , cxxSources
  , dataDir
  , dataFiles
  , extraSrcFiles
  , usedExtensions
  , defaultLanguage
  , extraLibDirs
  , ldOptions
  , extraLibs
  , hcOptions
  , hsSourceDirs
  , includeDirs
  , installIncludes
  , libExposed
  , otherModules
  , buildType
  , pkgBuildableComponents
  , pkgconfigDepends
  , targetBuildDepends
  )
import Distribution.Types.Component (Component (..), componentBuildInfo, componentName)
import Distribution.Types.Dependency (depLibraries, depPkgName)
import Distribution.Types.ExeDependency (ExeDependency (..))
import Distribution.Types.UnqualComponentName (UnqualComponentName)
import Distribution.Types.BuildType (BuildType (Custom, Configure))
import Distribution.Types.PackageName (PackageName, unPackageName)
import Distribution.Types.PkgconfigDependency (PkgconfigDependency (..))
import Distribution.Types.PkgconfigName (unPkgconfigName)
import Distribution.Types.UnqualComponentName (unUnqualComponentName, unqualComponentNameToPackageName)
import Distribution.Utils.Path (getSymbolicPath)

import Distribution.Simple.BuildPaths (autogenPathsModuleName)
import Distribution.Simple.Utils (ordNub)

import Language.Haskell.Extension (Language (Haskell98))

import Distribution.Client.Buck2.Configure (ConfiguredComponent (..), ConfiguredComponents, ConfiguredReexport (..))
import Distribution.Client.Buck2.LocalPackages (nonLibraryTargetName)
import Distribution.Client.Buck2.Spec

-- | Maps every local project package's name to the buck2 cell-relative
-- directory its @BUCK@ file lives in (@.@ for one at the project root), so
-- a dependency on another local package can be turned into a fully
-- qualified target label.
type LocalPackageIndex = Map PackageName LocalPackage

data LocalPackage = LocalPackage
  { lpDescription :: PackageDescription
  }

-- | A generated file that lives in the package's @cabal-buck2\/autogen@
-- directory (a component's @cabal_macros.h@, the package's own
-- @Paths_\<pkg\>@ module, a @detailed-0.9@ test-suite's stub @Main@), and
-- needs an @export_file()@ entry in @cabal-buck2\/autogen\/BUCK@ (see
-- "Distribution.Client.Buck2.Write", which writes both) so it can be
-- referenced - by a component's @cabal_component@, or by a hand-written rule
-- elsewhere in the project - as a real, buck2-tracked target instead of an
-- untracked path string.
data AutogenFile = AutogenFile
  { autogenName :: String
  -- ^ The name of its @export_file()@ target.
  , autogenPath :: FilePath
  -- ^ Relative to @cabal-buck2\/autogen@.
  , autogenContents :: String
  }
  deriving (Eq, Ord)

-- | What is generated for one package: its build spec,
-- and the autogen files it needs.
data PackageTargets = PackageTargets
  { ptSpec :: BuildSpec
  , ptComponentCount :: Int
  , ptAutogenFiles :: [AutogenFile]
  , ptNotes :: [String]
  -- ^ What was left out because the build plan doesn't include it.
  }

-- | One component's contribution to a 'PackageTargets': its entry in the
-- spec (none if it was skipped), its autogen files, and the warnings
-- produced along the way.
data ComponentTargets = ComponentTargets
  { ctSpec :: [SpecComponent]
  , ctAutogen :: [AutogenFile]
  , ctWarnings :: [String]
  -- ^ Problems: components that can't be built.
  , ctNotes :: [String]
  -- ^ Components left out because the build plan doesn't include them.
  }

instance Semigroup ComponentTargets where
  ComponentTargets s1 a1 w1 n1 <> ComponentTargets s2 a2 w2 n2 = ComponentTargets (s1 ++ s2) (a1 ++ a2) (w1 ++ w2) (n1 ++ n2)

instance Monoid ComponentTargets where
  mempty = ComponentTargets [] [] [] []

componentTargets :: SpecComponent -> [AutogenFile] -> ComponentTargets
componentTargets component files = mempty{ctSpec = [component], ctAutogen = files}

-- | What the modules of a package's components are found in.
data Sources = Sources
  { sourceFiles :: Set FilePath
  -- ^ The package's source files, relative to its directory.
  , providedModules :: Set ModuleName.ModuleName
  -- ^ The modules that the package's own @Setup.hs@ would have generated,
  -- which the project provides instead (see 'SrcProvided').
  }

-- | Generate the buck2 targets for every buildable component of a local
-- package, along with the warnings for the components that had to be
-- skipped (and why). This does no IO: the source files it looks for are
-- given as a set of paths (relative to the package's directory), which
-- must include every path 'sourceCandidates' lists that exists.
generatePackageTargets
  :: LocalPackageIndex
  -> FilePath
  -- ^ The project root.
  -> ConfiguredComponents
  -> Set String
  -- ^ Every @build-tool-depends:@ executable name
  -- "Distribution.Client.Buck2.Prebuilt" resolved a real *external*
  -- binary for (and generated an @export_file()@ target for) - see
  -- 'specComponent'.
  -> Set FilePath
  -> Set (PackageName, LibraryName)
  -- ^ Libraries (of any package) that don't get a rule: a component that
  -- depends on one doesn't either.
  -> Bool
  -- ^ Whether this is a package of the project, as opposed to a dependency
  -- that is built like one. A dependency has components that nothing
  -- needs (its tests, say), which are skipped without a warning.
  -> Bool
  -- ^ Whether the package has @build-type: Custom@, and is built as if it
  -- didn't (@--enable-custom-setup@), so its @Setup.hs@ isn't run: the
  -- modules that would have generated (its @autogen-modules@, other than
  -- the ones generated here) are up to the project.
  -> PackageDescription
  -> (PackageTargets, [String])
generatePackageTargets localIndex projectRoot configuredComponents externalBuildTools sources skippedLibs inProject customSetup pkgDesc =
  (targets, concatMap ctWarnings results)
  where
    generate = generateComponent localIndex projectRoot configuredComponents externalBuildTools (Sources sources provided) skippedLibs inProject pkgDesc
    provided
      | customSetup =
          Set.fromList
            [ m
            | comp <- pkgBuildableComponents pkgDesc
            , m <- autogenModules (componentBuildInfo comp)
            , m /= autogenPathsModuleName pkgDesc
            ]
      | otherwise = Set.empty
    comps = map configured (pkgBuildableComponents pkgDesc)

    -- The component as configuring left it: with what a @configure@ script
    -- found (in a @.buildinfo@ file) added to it.
    configured comp = maybe comp (\cc -> withBuildInfo (ccBuildInfo cc) comp) (configuredFor pkgDesc configuredComponents comp)

    results = map generate comps
    components = [c{scBootSrcs = bootSources sources (scSrcs c)} | c <- concatMap ctSpec results]
    targets =
      PackageTargets
        { ptSpec = packageSpec pkgDesc (packageGhcOptions pkgDesc configuredComponents) components
        , ptComponentCount = length components
        , ptAutogenFiles = dedupAutogenFiles (concatMap ctAutogen results)
        , ptNotes = concatMap ctNotes results
        }

-- | What configuring a component produced, or 'Nothing' if it wasn't
-- configured because the build plan doesn't include it (a test-suite when
-- tests aren't enabled, say). Callers skip such a component.
configuredFor :: PackageDescription -> ConfiguredComponents -> Component -> Maybe ConfiguredComponent
configuredFor pkgDesc configuredComponents comp = Map.lookup (packageName pkgDesc, componentName comp) configuredComponents

-- | A component with its build info replaced.
withBuildInfo :: BuildInfo -> Component -> Component
withBuildInfo bi comp = case comp of
  CLib lib -> CLib lib{libBuildInfo = bi}
  CFLib flib -> CFLib flib{foreignLibBuildInfo = bi}
  CExe exe -> CExe exe{buildInfo = bi}
  CTest test -> CTest test{testBuildInfo = bi}
  CBench bench -> CBench bench{benchmarkBuildInfo = bi}

-- | Two components referencing the same autogen file (the package's
-- @Paths_\<pkg\>@ module) each produce it; keep one entry per target, at the
-- position of the first, with the contents of the last.
dedupAutogenFiles :: [AutogenFile] -> [AutogenFile]
dedupAutogenFiles files =
  [ f{autogenContents = latest Map.! autogenName f}
  | f <- nubBy ((==) `on` autogenName) files
  ]
  where
    latest = Map.fromList [(autogenName f, autogenContents f) | f <- files]

generateComponent
  :: LocalPackageIndex
  -> FilePath
  -> ConfiguredComponents
  -> Set String
  -> Sources
  -> Set (PackageName, LibraryName)
  -> Bool
  -> PackageDescription
  -> Component
  -> ComponentTargets
generateComponent localIndex projectRoot configuredComponents externalBuildTools sources skippedLibs inProject pkgDesc comp = case comp of
  CLib lib -> ifNotOnSkippedLib (libBuildInfo lib) (libTargetName (packageName pkgDesc) (libName lib)) Library $ library (libTargetName (packageName pkgDesc) (libName lib)) lib
  CExe exe -> withExeName (unUnqualComponentName (exeName exe)) $ ifNotOnSkippedLib (componentBuildInfo comp) (nonLibraryTargetName "-exe" pkgDesc (exeName exe)) Executable $ executable exe
  CTest test -> ifNotOnSkippedLib (componentBuildInfo comp) (nonLibraryTargetName "-test" pkgDesc (testName test)) TestSuite $ testSuite test
  CBench bench -> ifNotOnSkippedLib (componentBuildInfo comp) (nonLibraryTargetName "-bench" pkgDesc (benchmarkName bench)) Benchmark $ benchmark bench
  CFLib _ -> skip "foreign library (not supported yet)"
  where
    skip = skipBecause []

    -- Tools are found by the name of their file, which is that of the
    -- executable, not necessarily that of its target.
    withExeName exe ct = ct{ctSpec = [c{scExeName = if scName c == exe then Nothing else Just exe} | c <- ctSpec ct]}

    -- A component that wasn't configured, because the build plan doesn't
    -- include it. For the project's own packages that means a stanza that
    -- isn't enabled, which the user may want to know, but is not an error.
    notConfigured what
      | inProject = mempty{ctNotes = ["cabal buck2: no targets for " ++ what ++ " in package " ++ unPackageName (packageName pkgDesc) ++ " (not in the build plan: is its stanza enabled?)"]}
      | otherwise = mempty

    -- Skip a component, with the warnings for the problems that led to it
    -- followed by the skip itself.
    skipBecause problems why =
      mempty{ctWarnings = problems ++ ["cabal buck2: skipping " ++ why ++ " in package " ++ unPackageName (packageName pkgDesc)]}

    -- A component the build plan doesn't include is left out without
    -- further ado, whatever it needs. Otherwise, a component that
    -- build-depends on a library that was skipped (see
    -- 'skippedLibs') can't be built either - it would emit a rule whose
    -- own @deps@ references a target that was never generated, which buck2
    -- rejects outright ("Unknown target") at analysis time for the whole
    -- build, not just a warning.
    ifNotOnSkippedLib bi targetName kind act
      | isNothing configured = notConfigured (kindName kind ++ " " ++ targetName)
      | buildType pkgDesc == Custom =
          skip (kindName kind ++ " " ++ targetName ++ " (build-type: Custom needs its Setup.hs to be run, unless --enable-custom-setup)")
      | unsupported : _ <- unsupportedSources bi =
          skip (kindName kind ++ " " ++ targetName ++ " (" ++ unsupported ++ " aren't supported)")
      | Left problem <- buck2Fields kind bi =
          skip (kindName kind ++ " " ++ targetName ++ " (" ++ problem ++ ")")
      | otherwise =
          case [(dp, ln) | d <- targetBuildDepends bi, let dp = depPkgName d, ln <- NES.toList (depLibraries d), (dp, ln) `Set.member` skippedLibs] of
            ((dp, ln) : _) ->
              skip
                ( kindName kind
                    ++ " "
                    ++ targetName
                    ++ " (depends on "
                    ++ libTargetName dp ln
                    ++ ", itself skipped)"
                )
            [] -> act

    configured = configuredFor pkgDesc configuredComponents comp

    library targetName lib = case configured of
      Nothing -> notConfigured ("library " ++ targetName)
      Just cc -> case resolveModules sources cc bi (exposedModules lib ++ otherModules bi) of
        Left problems -> skipBecause problems ("library " ++ targetName ++ " (couldn't resolve all its modules)")
        Right (srcs, srcAutogen) ->
          let reexports = [SpecReexport (prettyShow (crName r)) (prettyShow (crOriginal r)) (specDep <$> crFrom r) | r <- ccReexports cc]
              -- A library with no code at all (a compatibility package, say)
              -- has nothing to build, which a rule can't have.
              extra :: [(ModuleName.ModuleName, AutogenFile)]
              extra
                | null srcs && null (cSources bi) && null (cxxSources bi) && null (asmSources bi) && null (cmmSources bi) = [(ModuleName.fromString "CabalBuck2Empty", emptyModule targetName)]
                | otherwise = []
           in componentTargets
                (specComponent localIndex externalBuildTools Library targetName bi)
                  { scSrcs = srcs ++ [(prettyShow m, SrcAutogen (autogenName f)) | (m, f) <- extra]
                  , scReexports = reexports
                  , scHiddenModules = map prettyShow (otherModules bi)
                  , scExposed = libExposed lib
                  , scGeneratedIncludeDirs = generatedIncludeDirs projectRoot pkgDesc cc bi
                  , scHscOptions = ccHscOptions cc
                  }
                (macrosHeader targetName cc ++ srcAutogen ++ map snd extra)
      where
        bi = libBuildInfo lib

    -- An executable, benchmark or test-suite: all the same shape (a main
    -- module over some others), differing only in the spec's kind and test
    -- arguments.
    executableLike kind targetName cc bi mainSrc otherSrcs srcAutogen =
      componentTargets
        (specComponent localIndex externalBuildTools kind targetName bi){scMainIs = Just mainSrc, scSrcs = otherSrcs, scTestArgs = ccTestArgs cc, scGeneratedIncludeDirs = generatedIncludeDirs projectRoot pkgDesc cc bi, scHscOptions = ccHscOptions cc}
        (macrosHeader targetName cc ++ srcAutogen)

    -- The shape shared by an executable, an @exitcode-stdio-1.0@
    -- test-suite and benchmark: a @main-is@ file over the @other-modules@.
    mainIsComponent kind targetName bi mainIs = case configured of
      Nothing -> notConfigured (kindName kind ++ " " ++ targetName)
      Just cc -> case (resolveMainIs (sourceFiles sources) bi mainIs, resolveModules sources cc bi (otherModules bi)) of
        (Right mainSrc, Right (otherSrcs, srcAutogen)) ->
          executableLike kind targetName cc bi (SrcFile mainSrc) otherSrcs srcAutogen
        (mainRes, othersRes) ->
          skipBecause (problemsOf mainRes ++ problemsOf othersRes) (kindName kind ++ " " ++ targetName ++ " (couldn't resolve all its modules)")

    executable exe = mainIsComponent Executable targetName bi (getSymbolicPath (modulePath exe))
      where
        bi = componentBuildInfo (CExe exe)
        targetName = nonLibraryTargetName "-exe" pkgDesc (exeName exe)

    -- A benchmark's own 'BenchmarkExeV10' is exactly 'TestSuiteExeV10's
    -- shape (a version-tagged main-is path over the same 'BuildInfo') -
    -- and unlike a test-suite, @cabal bench@ has no special "run it and
    -- report a testsuite-style result" semantics of its own, just
    -- "build and run this executable" - so this maps onto the same thing
    -- as an executable.
    benchmark bench = case benchmarkInterface bench of
      BenchmarkExeV10 _ver mainIs -> mainIsComponent Benchmark targetName bi (getSymbolicPath mainIs)
      _ ->
        skip
          ( "benchmark "
              ++ targetName
              ++ " (only exitcode-stdio-1.0 benchmarks are supported)"
          )
      where
        bi = componentBuildInfo (CBench bench)
        targetName = nonLibraryTargetName "-bench" pkgDesc (benchmarkName bench)

    testSuite test = case testInterface test of
      TestSuiteExeV10 _ver mainIs -> mainIsComponent TestSuite targetName bi (getSymbolicPath mainIs)
      -- A @detailed-0.9@ test-suite's own module (named via
      -- @test-module:@, not @other-modules:@ - real Cabal synthesises a
      -- whole separate internal sub-library exposing just this one
      -- module, see 'Distribution.Simple.Build.testSuiteLibV09AsLibAndExe')
      -- exports @tests :: IO ['Distribution.TestSuite.Test']@, and real
      -- Cabal's own Setup.hs generates a tiny stub 'Main' importing it
      -- and calling into 'Distribution.Simple.Test.LibV09.stubMain' -
      -- which then blocks reading a @(logFilePath, testSuiteName)@ pair
      -- off *stdin*, written by the parent @cabal test@ process, before
      -- it'll run anything at all (see that module's own 'stubMain').
      -- That stdin handshake has nothing to do with buck2 - a
      -- @haskell_test()@ just execs the compiled binary and checks its
      -- exit code, the same as @exitcode-stdio-1.0@ - so reusing real
      -- Cabal's own stub verbatim would need a wrapper script to feed it
      -- a fake handshake for no real benefit (nothing here ever reads
      -- the machine-readable log it writes). Generates a self-contained
      -- stub instead, calling only 'Distribution.TestSuite's own public
      -- API directly (a real, documented, GHC-version-independent
      -- interface - not reimplementing anything real Cabal doesn't
      -- already expose for exactly this purpose): runs every 'Test'
      -- in turn, printing a human-readable pass\/fail\/error line per
      -- test to stdout, exiting non-zero if anything failed or errored.
      -- Needs no new build-depends beyond what real Cabal already
      -- requires the user to declare for their own @tests@ module to
      -- even type-check (@Distribution.TestSuite@ lives in the @Cabal@
      -- library itself).
      TestSuiteLibV09 _ver testModule -> case configured of
        Nothing -> notConfigured ("test-suite " ++ targetName)
        Just cc -> case (resolveModules sources cc bi [testModule], resolveModules sources cc bi (otherModules bi)) of
          (Right (testModSrc, testModAutogen), Right (otherSrcs, otherAutogen)) ->
            let (stubSrc, stubFile) = detailedTestStub targetName testModule
             in executableLike TestSuite targetName cc bi stubSrc (testModSrc ++ otherSrcs) (stubFile : testModAutogen ++ otherAutogen)
          (testModRes, othersRes) ->
            skipBecause (problemsOf testModRes ++ problemsOf othersRes) ("test-suite " ++ targetName ++ " (couldn't resolve all its modules)")
      _ ->
        skip
          ( "test-suite "
              ++ targetName
              ++ " (only exitcode-stdio-1.0 and detailed-0.9 test-suites are supported)"
          )
      where
        bi = componentBuildInfo (CTest test)
        targetName = nonLibraryTargetName "-test" pkgDesc (testName test)

    problemsOf = fromLeft []

-- | Kinds of source that a component has, that aren't built (yet).
unsupportedSources :: BuildInfo -> [String]
unsupportedSources bi =
  [ what
  | (what, files) <-
      [ ("js-sources", map getSymbolicPath (jsSources bi))
      ]
  , not (null files)
  ]

-- | A module with nothing in it, for a library to have one (a rule can't have
-- none). It imports nothing, not even the Prelude, as the library may not
-- depend on @base@.
emptyModule :: String -> AutogenFile
emptyModule targetName =
  AutogenFile
    { autogenName = targetName ++ "-empty"
    , autogenPath = "empty" </> targetName </> "CabalBuck2Empty.hs"
    , autogenContents = "{-# LANGUAGE NoImplicitPrelude #-}\n-- @generated by `cabal buck2` - do not edit by hand.\nmodule CabalBuck2Empty () where\n"
    }

-- | Where a @configure@ script (for a package with the @Configure@ build type)
-- put the headers it generated: in the build directory, in a directory like
-- each of the package's relative @include-dirs@.
generatedIncludeDirs :: FilePath -> PackageDescription -> ConfiguredComponent -> BuildInfo -> [FilePath]
generatedIncludeDirs projectRoot pkgDesc cc bi
  | buildType pkgDesc == Configure =
      [ makeRelative projectRoot (ccBuildDir cc) </> dir
      | d <- includeDirs bi
      , let dir = getSymbolicPath d
      , isRelative dir
      ]
  | otherwise = []

-- | A package's build spec.
packageSpec :: PackageDescription -> [String] -> [SpecComponent] -> BuildSpec
packageSpec pkgDesc projectGhcOptions components =
  BuildSpec
    { specPackageName = unPackageName (packageName pkgDesc)
    , specPackageVersion = prettyShow (packageVersion pkgDesc)
    , specGhcOptions = projectGhcOptions
    , -- These are patterns buck2 globs for, as the .cabal file wrote them:
      -- `./foo.jpg` is a fine Cabal pattern but not a valid buck2 path.
      specDataDir = normalise (getSymbolicPath (dataDir pkgDesc))
    , specDataFiles = map (normalise . getSymbolicPath) (dataFiles pkgDesc)
    , specExtraSourceFiles = map (normalise . getSymbolicPath) (extraSrcFiles pkgDesc)
    , specComponents = components
    }

-- | A component of a build spec, from its 'BuildInfo'. The kind-specific
-- parts (main module, other sources, test arguments) are left empty.
specComponent :: LocalPackageIndex -> Set String -> ComponentKind -> String -> BuildInfo -> SpecComponent
specComponent localIndex externalBuildTools kind name bi =
  SpecComponent
    { scKind = kind
    , scName = name
    , scExeName = Nothing
    , scMainIs = Nothing
    , scSrcs = []
    , scBootSrcs = []
    , scTestArgs = []
    , scGhcOptions = map T.unpack (hcOptions GHC bi)
    , scCppOptions = map T.unpack (cppOptions bi)
    , -- As Cabal does, rather than GHC's own default (GHC2021).
      scLanguage = Just (prettyShow (fromMaybe Haskell98 (defaultLanguage bi)))
    , scExtensions = map prettyShow (usedExtensions bi)
    , scExtraLibraries = map T.unpack (extraLibs bi)
    , scLdOptions = map T.unpack (ldOptions bi)
    , scExtraLibDirs = map getSymbolicPath (extraLibDirs bi)
    , scDeps = map specDep (libraryDeps bi)
    , scReexports = []
    , scHiddenModules = []
    , scBuildTools = mapMaybe buildToolSpec (ordNub [tool | tool <- declaredBuildTools bi, tool `notElem` ignoredBuildTools fields])
    , scSpliceDepends = map specDep <$> spliceDepends fields
    , -- Without x-buck2-run-tool-depends, a component runs with all of its
      -- build-tool-depends on PATH, as it does with cabal test, cabal bench
      -- and cabal run.
      scRunTools =
        if kind == Library
          then []
          else mapMaybe buildToolSpec (ordNub (fromMaybe (declaredBuildTools bi) (runTools fields)))
    , scCSources = map getSymbolicPath (cSources bi)
    , scCxxSources = map getSymbolicPath (cxxSources bi)
    , scCmmSources = map getSymbolicPath (cmmSources bi)
    , scAsmSources = map getSymbolicPath (asmSources bi)
    , scAsmOptions = map T.unpack (asmOptions bi)
    , scCcOptions = map T.unpack (ccOptions bi)
    , scCxxOptions = map T.unpack (cxxOptions bi)
    , scIncludeDirs = map getSymbolicPath (includeDirs bi)
    , scInstallIncludes = [(getSymbolicPath h, IncludeNotInPackage) | kind == Library, h <- installIncludes bi]
    , scExposed = True
    , scHscOptions = []
    , scGeneratedIncludeDirs = []
    , scPkgconfig = ordNub [unPkgconfigName n | PkgconfigDependency n _ <- pkgconfigDepends bi]
    }
  where
    -- ifNotOnSkippedLib skips a component whose fields can't be read, so
    -- the error case can't happen here.
    fields = either (const (Buck2Fields [] Nothing Nothing)) id (buck2Fields kind bi)
    -- A tool that's neither built by this project nor resolved to a real
    -- external binary can't be put on PATH by buck2: dropped, silently -
    -- most build-tool-depends are Setup.hs-time tools nothing needs on PATH.
    buildToolSpec (pn, exe) = case Map.lookup pn localIndex of
      Just lp -> Just (LocalTool (nonLibraryTargetName "-exe" (lpDescription lp) exe) (unPackageName pn))
      Nothing
        | n `Set.member` externalBuildTools -> Just (ExternalTool n)
        | otherwise -> Nothing
      where
        n = unUnqualComponentName exe

-- | The dependencies that a component declares in cabal-buck2's special
-- Cabal extension fields.
data Buck2Fields = Buck2Fields
  { ignoredBuildTools :: [(PackageName, UnqualComponentName)]
  -- ^ The tools in @x-buck2-ignore-build-tool-depends@. Theses are tools that were
  -- listed in in @build-tool-depends@, but which aren't truly needed for the build.
  , runTools :: Maybe [(PackageName, UnqualComponentName)]
  -- ^ The tools in @x-buck2-run-tool-depends@, which the component needs on
  -- @PATH@ when it runs. This is 'Nothing' if the component doesn't have
  -- the field, and an empty list if the field is empty.
  , spliceDepends :: Maybe [(PackageName, LibraryName)]
  -- ^ The libraries in @x-buck2-splice-depends@, whose code the
  -- component's Template Haskell splices run. This is 'Nothing' if the
  -- component doesn't have the field, and an empty list if the field is
  -- empty.
  }

-- | Reads a component's 'Buck2Fields'.
--
-- Each field is a comma-separated list, written as in the Cabal field that
-- it refines.
--
-- The result is an
-- error message if a field can't be parsed, if
-- @x-buck2-ignore-build-tool-depends@ lists a tool that
-- @build-tool-depends@ doesn't, if a library has
-- @x-buck2-run-tool-depends@, or if @x-buck2-splice-depends@
-- lists a library that @build-depends@ doesn't.
buck2Fields :: ComponentKind -> BuildInfo -> Either String Buck2Fields
buck2Fields kind bi = do
  ignored <- fromMaybe [] <$> field ignoreField tool
  runtime <- field runField tool
  splice <- fmap (map internal . concat) <$> field spliceField library
  case [t | t <- ignored, t `notElem` declaredBuildTools bi] of
    t : _ -> Left (ignoreField ++ " lists " ++ toolName t ++ ", which build-tool-depends doesn't")
    [] -> pure ()
  when (kind == Library && isJust runtime) $
    Left (runField ++ " is only for components that run")
  -- A library in x-buck2-splice-depends must also be in build-depends,
  -- which is what makes the component depend on it and link it.
  case [l | l <- fromMaybe [] splice, l `notElem` libraryDeps bi] of
    l : _ -> Left (spliceField ++ " lists " ++ libName l ++ ", which build-depends doesn't")
    [] -> pure ()
  pure (Buck2Fields ignored runtime splice)
  where
    ignoreField = "x-buck2-ignore-build-tool-depends"
    runField = "x-buck2-run-tool-depends"
    spliceField = "x-buck2-splice-depends"
    -- The items that a field lists, or Nothing if the component doesn't
    -- have the field.
    field name item = case [T.unpack value | (key, value) <- customFieldsBI bi, map toLower (T.unpack key) == name] of
      [] -> Right Nothing
      values -> Just . concat <$> traverse (traverse (parsed name item) . items) values
    items = filter (not . null) . map (dropWhile isSpace . dropWhileEnd isSpace) . splitOnCommas
    splitOnCommas s = case break (== ',') s of
      (item, _ : rest) -> item : splitOnCommas rest
      (item, []) -> [item]
    parsed name item s = either (\err -> Left (name ++ ": can't read " ++ show s ++ ": " ++ err)) (Right . item) (eitherParsec s)
    tool (ExeDependency pn exe _) = (pn, exe)
    library d = [(depPkgName d, ln) | ln <- NES.toList (depLibraries d)]
    -- Before cabal-version 3.4, build-depends may name one of the package's
    -- own sublibraries without the package's name, and Cabal reads it as
    -- that sublibrary. A name here is read the same way.
    internal l@(pn, LMainLibName)
      | l `notElem` libraryDeps bi
      , d : _ <- [d | d@(_, LSubLibName n) <- libraryDeps bi, unqualComponentNameToPackageName n == pn] =
          d
    internal l = l
    toolName (pn, exe) = prettyShow pn ++ ":" ++ prettyShow exe
    libName (pn, LMainLibName) = prettyShow pn
    libName (pn, LSubLibName n) = prettyShow pn ++ ":" ++ prettyShow n

-- | The tools listed by a component's @build-tool-depends@ lists.
declaredBuildTools :: BuildInfo -> [(PackageName, UnqualComponentName)]
declaredBuildTools bi = [(pn, exe) | ExeDependency pn exe _ <- buildToolDepends bi]

-- | The project's GHC options for a package: the @ghc-options@ of its
-- @package@ stanza in @cabal.project@, or @--ghc-options@ on the command
-- line. Every component of a package has the same ones, so any one
-- component's will do. There are none if no component of the package was
-- configured.
packageGhcOptions :: PackageDescription -> ConfiguredComponents -> [String]
packageGhcOptions pkgDesc configuredComponents =
  fromMaybe [] . listToMaybe $
    [ ccGhcProgramArgs cc
    | comp <- pkgBuildableComponents pkgDesc
    , Just cc <- [configuredFor pkgDesc configuredComponents comp]
    ]

-- | The component's @cabal_macros.h@. Cabal generates one for every
-- component, whether it uses CPP or not, and @cabal_component@ (in
-- buck2\/cabal.bzl) makes the component include it.
macrosHeader :: String -> ConfiguredComponent -> [AutogenFile]
macrosHeader targetName cc =
  [ AutogenFile
      { autogenName = targetName ++ "-cabal-macros"
      , autogenPath = targetName </> "cabal_macros.h"
      , autogenContents = contents
      }
  | Just contents <- [Map.lookup "cabal_macros.h" (ccAutogenFiles cc)]
  ]

-- | The buck2 target name for one of a package's libraries: the package
-- name itself for the main (unnamed) library, matching every other
-- reference to it (@packages = [...]@, other packages' @build-depends@,
-- ...); the sub-library's own unqualified name otherwise - always unique
-- within one package's BUCK file, since Cabal itself already requires
-- every component name in a package to be distinct.
libTargetName :: PackageName -> LibraryName -> String
libTargetName pn LMainLibName = unPackageName pn
libTargetName _ (LSubLibName n) = unUnqualComponentName n

-- | Every library a component depends on: its @build-depends@, each of which
-- may name more than one library of a package via @pkg:sublib@ - see
-- 'depLibraries'.
libraryDeps :: BuildInfo -> [(PackageName, LibraryName)]
libraryDeps bi =
  ordNub
    [ (depPkgName d, ln)
    | d <- targetBuildDepends bi
    , ln <- NES.toList (depLibraries d)
    ]

-- | The library, or the package's main one, that a dependency names.
specDep :: (PackageName, LibraryName) -> SpecDep
specDep (pn, ln) =
  SpecDep
    { depPackage = unPackageName pn
    , depLibrary = case ln of
        LSubLibName n -> Just (unUnqualComponentName n)
        LMainLibName -> Nothing
    }

-- | Resolve each module to its source. A module that Cabal generated for the
-- component, such as @Paths_\<pkg\>@, is one of its autogen files. Any other
-- module is looked for in each of the @hs-source-dirs@, with each of the
-- extensions that buck2\/haskell.bzl knows how to preprocess (@.hs@, @.lhs@,
-- @.hsc@ and so on). Files are looked up in @sources@ (see
-- 'sourceCandidates'). The result has a @(moduleName, source)@ pair for each
-- module, for the dict form of @srcs@. Unlike the list form, the dict form
-- works even when the @hs-source-dirs@ aren't the directory of the buck2
-- package. It also has the autogen files that the modules need.
--
-- If any module can't be resolved, the result is 'Left', with a description
-- of each one that couldn't. The caller then skips the whole component,
-- rather than writing a rule that refers to a source file that doesn't
-- exist. buck2 doesn't just warn about such a rule: it fails while it
-- evaluates the @BUCK@ file. A @buck2 build //...@ evaluates every @BUCK@
-- file first, so one missing module would stop the whole build.
resolveModules :: Sources -> ConfiguredComponent -> BuildInfo -> [ModuleName.ModuleName] -> Either [String] ([(String, Src)], [AutogenFile])
resolveModules sources cc bi mods =
  case partitionEithers (map (resolveOne sources cc bi) mods) of
    ([], triples) -> Right ([(n, v) | (n, v, _) <- triples], concat [fs | (_, _, fs) <- triples])
    (problems, _) -> Left problems

resolveOne :: Sources -> ConfiguredComponent -> BuildInfo -> ModuleName.ModuleName -> Either String (String, Src, [AutogenFile])
resolveOne sources cc bi m
  | Just file <- autogenModuleFile cc m = Right (prettyShow m, SrcAutogen (autogenName file), [file])
  | otherwise = case firstExisting (sourceFiles sources) (moduleCandidates bi m) of
      Just real -> Right (prettyShow m, SrcFile real, [])
      Nothing
        | m `Set.member` providedModules sources -> Right (prettyShow m, SrcProvided, [])
        | otherwise ->
            Left $
              "cabal buck2: couldn't find a source file for module "
                ++ prettyShow m
                ++ " under "
                ++ intercalate ", " (sourceDirs bi)

-- | The source of a module, if Cabal generated it for the component when it
-- configured it, as it does @Paths_\<pkg\>@ and @PackageInfo_\<pkg\>@.
--
-- The module is referred to from @srcs@ by its @export_file()@ target rather
-- than by a path. @cabal-buck2\/autogen\/@ has its own @BUCK@ file, so it is
-- a different buck2 package from the one that the sources are in, and a file
-- there can't be named by a path relative to the package.
autogenModuleFile :: ConfiguredComponent -> ModuleName.ModuleName -> Maybe AutogenFile
autogenModuleFile cc m = do
  contents <- Map.lookup path (ccAutogenFiles cc)
  Just AutogenFile{autogenName = ModuleName.toFilePath m, autogenPath = path, autogenContents = contents}
  where
    path = ModuleName.toFilePath m <.> "hs"

-- | A @detailed-0.9@ test-suite's own stub @Main@ - see 'testSuite's own
-- haddock for why this is a from-scratch driver over
-- @Distribution.TestSuite@'s public API, not real Cabal's own
-- @Setup.hs@-generated one (@Distribution.Simple.Test.LibV09.stubMain@,
-- which expects a handshake over stdin buck2 has no way to provide).
-- Returned as the test-suite's @main_is@ source, along with the file,
-- referenced by target for the same reason as 'autogenModuleFile'.
detailedTestStub :: String -> ModuleName.ModuleName -> (Src, AutogenFile)
detailedTestStub targetName testModule = (SrcAutogen name, file)
  where
    name = targetName ++ "-stub-main"
    file = AutogenFile{autogenName = name, autogenPath = targetName </> "Main.hs", autogenContents = contents}
    contents =
      unlines
        [ "-- @generated by `cabal buck2` - do not edit by hand."
        , "module Main (main) where"
        , ""
        , "import Distribution.TestSuite"
        , "import qualified " ++ prettyShow testModule ++ " as CabalBuck2TestModule"
        , "import System.Exit (ExitCode (..), exitWith)"
        , ""
        , "main :: IO ()"
        , "main = do"
        , "  ts <- CabalBuck2TestModule.tests"
        , "  oks <- mapM runTest ts"
        , "  exitWith (if and oks then ExitSuccess else ExitFailure 1)"
        , ""
        , "runTest :: Test -> IO Bool"
        , "runTest (Test ti) = run ti >>= report (name ti)"
        , "runTest (Group _ _ ts) = and <$> mapM runTest ts"
        , "runTest (ExtraOptions _ t) = runTest t"
        , ""
        , "report :: String -> Progress -> IO Bool"
        , "report n (Progress msg next) = putStrLn (n ++ \": \" ++ msg) >> next >>= report n"
        , "report n (Finished Pass) = putStrLn (n ++ \": PASS\") >> return True"
        , "report n (Finished (Fail msg)) = putStrLn (n ++ \": FAIL: \" ++ msg) >> return False"
        , "report n (Finished (Error msg)) = putStrLn (n ++ \": ERROR: \" ++ msg) >> return False"
        ]

-- | The files a module's source could be, in order of preference: in each
-- of the @hs-source-dirs@ in turn, with each extension buck2/haskell.bzl's
-- own srcs-resolution (@_resolve_src@) knows to run through
-- hsc2hs()\/alex()\/happy().
moduleCandidates :: BuildInfo -> ModuleName.ModuleName -> [FilePath]
moduleCandidates bi m = [normalise (dir </> ModuleName.toFilePath m <.> ext) | dir <- sourceDirs bi, ext <- ["hs", "lhs", "hsc", "x", "y", "ly"]]

-- | Where GHC looks for the boot file of a module whose source is the given
-- file: next to it.
bootCandidates :: FilePath -> [FilePath]
bootCandidates src = [replaceExtension src ext | ext <- ["hs-boot", "lhs-boot"]]

-- | The boot files of the modules with the given sources, that exist.
bootSources :: Set FilePath -> [(String, Src)] -> [(String, FilePath)]
bootSources sources srcs = [(m, boot) | (m, SrcFile src) <- srcs, Just boot <- [firstExisting sources (bootCandidates src)]]

mainIsCandidates :: BuildInfo -> FilePath -> [FilePath]
mainIsCandidates bi mainIs = [normalise (dir </> mainIs) | dir <- sourceDirs bi]

firstExisting :: Set FilePath -> [FilePath] -> Maybe FilePath
firstExisting sources = find (`Set.member` sources)

-- | 'Left' if the main-is file couldn't be found - see 'resolveModules'
-- for why the caller must skip the whole component rather than emit a
-- rule pointing at a nonexistent file.
resolveMainIs :: Set FilePath -> BuildInfo -> FilePath -> Either [String] FilePath
resolveMainIs sources bi mainIs =
  maybe (Left ["cabal buck2: couldn't find main-is file " ++ mainIs ++ " under " ++ intercalate ", " (sourceDirs bi)]) Right $
    firstExisting sources (mainIsCandidates bi mainIs)

-- | Every path (relative to the package's directory) that
-- 'generatePackageTargets' may look for a component's source in. The
-- generator does no IO, so callers check which of these exist and pass those
-- in.
sourceCandidates :: PackageDescription -> [FilePath]
sourceCandidates pkgDesc = ordNub (concatMap candidates (pkgBuildableComponents pkgDesc))
  where
    candidates comp = case comp of
      CLib lib -> modules bi (exposedModules lib ++ otherModules bi)
      CExe exe -> mainIs bi (getSymbolicPath (modulePath exe)) ++ modules bi (otherModules bi)
      CTest test -> case testInterface test of
        TestSuiteExeV10 _ main -> mainIs bi (getSymbolicPath main) ++ modules bi (otherModules bi)
        TestSuiteLibV09 _ testModule -> modules bi (testModule : otherModules bi)
        _ -> []
      CBench bench -> case benchmarkInterface bench of
        BenchmarkExeV10 _ main -> mainIs bi (getSymbolicPath main) ++ modules bi (otherModules bi)
        _ -> []
      CFLib _ -> []
      where
        bi = componentBuildInfo comp
    modules bi = concatMap (\m -> let cs = moduleCandidates bi m in cs ++ concatMap bootCandidates cs)
    mainIs = mainIsCandidates

sourceDirs :: BuildInfo -> [FilePath]
sourceDirs bi = case map getSymbolicPath (hsSourceDirs bi) of
  [] -> ["."]
  ds -> ds
