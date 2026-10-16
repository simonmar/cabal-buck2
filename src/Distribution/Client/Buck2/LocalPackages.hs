-- | Which packages of a project @cabal buck2@ builds from source with buck2
-- (rather than leaving to cabal), and facts about them that come from the
-- elaborated install plan rather than from their @.cabal@ files.
module Distribution.Client.Buck2.LocalPackages
  ( DependencyMode (..)
  , isBuiltLocally
  , planElab
  , builtLocalElabs
  , setupDependencyUnits
  , prebuiltUnits
  , packageSourceDir
  , componentNamesFor
  , BuiltPackage (..)
  , builtLocalPackages
  , translateCustomSetups
  , customSetupBuildType
  , warnCustomSetup
  , rootRelativeDir
  , nonLibraryTargetName
  , ToolTarget (..)
  , localToolTargets
  , localBuildTools
  , wantedBuildTools
  , packagesWithData
  , projectTestOptions
  ) where

import Distribution.Client.Compat.Prelude
import Prelude ()

import qualified Data.Map as Map
import qualified Data.Set as Set
import System.Directory (doesDirectoryExist, doesFileExist, listDirectory, removeDirectoryRecursive)
import System.FilePath (makeRelative, normalise, (</>))

import Distribution.Client.DistDirLayout (DistDirLayout (distUnpackedSrcDirectory, distUnpackedSrcRootDirectory))
import qualified Distribution.Client.InstallPlan as InstallPlan
import qualified Distribution.Compat.Graph as Graph
import Distribution.Client.ProjectPlanning
  ( ElaboratedConfiguredPackage (..)
  , ElaboratedInstallPlan
  )
import Distribution.Client.ProjectPlanning.Types
  ( BuildStyle (BuildAndInstall)
  , ElaboratedPackageOrComponent (ElabComponent, ElabPackage)
  , elabComponentName
  , elabLibDependencies
  , elabOrderExeDependencies
  , elabSetupDependencies
  )
import Distribution.Client.Types (confInstId)
import Distribution.Client.Types.PackageLocation (PackageLocation (..))
import Distribution.Types.UnitId (UnitId, newSimpleUnitId)

import Distribution.Package (HasUnitId (installedUnitId), PackageId, PackageInstalled (installedDepends), PackageName, packageId, packageName, unPackageName)
import Distribution.PackageDescription (PackageDescription)
import qualified Distribution.PackageDescription as PD
import Distribution.Simple.InstallDirs (PathTemplate)
import Distribution.Simple.Utils (die', info, ordNub, warn)
import Distribution.Types.Component (componentBuildInfo, componentName)
import Distribution.Types.ComponentName (ComponentName (CTestName))
import Distribution.Types.Dependency (depPkgName)
import Distribution.Types.ExeDependency (ExeDependency (..))
import Distribution.Types.UnqualComponentName (UnqualComponentName, unUnqualComponentName)


-- | Does buck2 (rather than cabal) build this package from source? True
-- for every genuinely local package, *plus* every non-local one whose own
-- build was forced 'inplace' by depending on one - when a non-local
-- package is forced inplace it must be built by buck2 from source too,
-- otherwise the build would contain multiple incompatible versions of the
-- local dependency. A real-world example is hackage-security in the cabal
-- project, which is not a local package but depends on the local
-- Cabal-syntax.
--
-- With 'DependenciesFromSource' that is every package that GHC doesn't come
-- with: the dependencies are unpacked from their tarballs and built like the
-- project's own packages, and nothing is left to the cabal store.
isBuiltLocally :: DependencyMode -> ElaboratedConfiguredPackage -> Bool
isBuiltLocally DependenciesFromSource _ = True
isBuiltLocally DependenciesFromStore elab = elabLocalToProject elab || elabBuildStyle elab /= BuildAndInstall

-- | The package of a plan node that is not a package of GHC's. One that is
-- already in the cabal store has been 'Installed', so is not 'Configured',
-- but its source is what buck2 builds with @--source-deps@.
planElab :: InstallPlan.GenericPlanPackage ipkg srcpkg -> Maybe srcpkg
planElab (InstallPlan.Configured spkg) = Just spkg
planElab (InstallPlan.Installed spkg) = Just spkg
planElab InstallPlan.PreExisting{} = Nothing

-- | The packages that buck2 builds from source: those 'isBuiltLocally' says
-- it does, that the project's packages need to be built or to be built
-- with. A package that is only a dependency of a package's @Setup.hs@
-- (@setup-depends@) is not needed, as nothing here runs a @Setup.hs@.
builtLocalElabs :: DependencyMode -> ElaboratedInstallPlan -> [ElaboratedConfiguredPackage]
builtLocalElabs mode plan =
  [ elab
  | Just elab <- map planElab (InstallPlan.toList plan)
  , isBuiltLocally mode elab
  , elabUnitId elab `Set.member` needed
  ]
  where
    needed = closure Set.empty [elabUnitId elab | Just elab <- map planElab (InstallPlan.toList plan), elabLocalToProject elab]
    closure seen [] = seen
    closure seen (uid : rest)
      | uid `Set.member` seen = closure seen rest
      | otherwise = case InstallPlan.lookup plan uid >>= planElab of
          Just elab ->
            closure (Set.insert uid seen) (libDependencies elab ++ elabOrderExeDependencies elab ++ rest)
          _ -> closure (Set.insert uid seen) rest
    -- Not 'elabOrderLibDependencies', which for a package that is elaborated
    -- as a whole (one with a @Custom@ build type) also has the dependencies
    -- of its @Setup.hs@.
    libDependencies elab = [newSimpleUnitId (confInstId dep) | (dep, _) <- elabLibDependencies elab]

-- | The packages (and what they need) that a @SetupHooks.hs@ of a package that
-- buck2 builds from source needs. They are not built by buck2: cabal builds
-- them, into its store, and the hooks are run from there.
setupDependencyUnits :: DependencyMode -> ElaboratedInstallPlan -> Set.Set UnitId
setupDependencyUnits mode plan =
  Set.fromList
    [ installedUnitId dep
    | elab <- builtLocalElabs mode plan
    , PD.buildType (elabPkgDescription elab) == PD.Hooks
    , dep <- InstallPlan.dependencyClosure plan [newSimpleUnitId (confInstId cid) | (cid, _) <- elabSetupDependencies elab]
    , -- GHC's own packages stay available.
      isJust (planElab dep)
    ]

-- | The packages that the packages buck2 builds from source need to be built
-- and linked: the libraries they depend on, and what those need. Not the
-- build tools (@build-tool-depends:@, such as the preprocessors), which are
-- programs that cabal built into its store and that buck2 runs from there,
-- found through the plan (see
-- 'Distribution.Client.Buck2.Prebuilt.generatePrebuilt'): nothing links
-- against the libraries that a tool was built from. Having those would be
-- harmful, too. A tool's package has to be built by cabal, but the same
-- package can also be installed in GHC's own package database (as with a Nix
-- @ghcWithPackages@) and be used from there as a library, and then there
-- would be two prebuilt libraries with the one name. The setup scripts that
-- cabal runs to build other packages (and what they need) are not among
-- them either, and having them would mean more than one version of some
-- packages.
prebuiltUnits :: DependencyMode -> ElaboratedInstallPlan -> Set.Set UnitId
prebuiltUnits mode plan = closure Set.empty (concatMap deps (builtLocalElabs mode plan))
  where
    deps elab = [newSimpleUnitId (confInstId dep) | (dep, _) <- elabLibDependencies elab]
    closure seen [] = seen
    closure seen (uid : rest)
      | uid `Set.member` seen = closure seen rest
      | otherwise = closure (Set.insert uid seen) (next uid ++ rest)
    next uid = case InstallPlan.lookup plan uid of
      Just (InstallPlan.PreExisting ipkg) -> installedDepends ipkg
      Just pkg | Just elab <- planElab pkg -> deps elab
      _ -> []

-- | How the dependencies of the project are built.
data DependencyMode
  = -- | By cabal, into its store, which the buck2 build then uses.
    DependenciesFromStore
  | -- | By buck2, like the project's own packages.
    DependenciesFromSource
  deriving (Eq)

-- | The directory on disk that holds the source of a package that buck2
-- builds from source. For a package that is local to the project, that is
-- always a 'LocalUnpackedPackage' directory. Any other package was unpacked
-- from its tarball to 'distUnpackedSrcDirectory' (see
-- "Distribution.Client.Buck2.Unpack").
--
-- That includes a @source-repository-package@. Its location holds the path
-- of the sdist tarball that cabal made from the checkout, not the path of the
-- checkout, so it was unpacked like any other tarball. Beware that
-- 'Distribution.Client.ProjectPlanning.Types.dataDirEnvVarForPackage' in
-- cabal-install uses that path as if it were the checkout directory, so it
-- isn't a good model to follow here.
packageSourceDir :: Verbosity -> DistDirLayout -> ElaboratedConfiguredPackage -> IO FilePath
packageSourceDir verbosity distDirLayout elab = case elabPkgSourceLocation elab of
  LocalUnpackedPackage dir -> return dir
  _ | elabLocalToProject elab -> unsupported
  LocalTarballPackage{} -> return unpackedPath
  RemoteTarballPackage{} -> return unpackedPath
  RepoTarballPackage{} -> return unpackedPath
  RemoteSourceRepoPackage _ (Just _) -> return unpackedPath
  RemoteSourceRepoPackage _ Nothing -> unsupported
  where
    unpackedPath = distUnpackedSrcDirectory distDirLayout (elabPkgSourceId elab)
    unsupported =
      die' verbosity $
        "cabal buck2: local package "
          ++ prettyShow (packageId elab)
          ++ " isn't an unpacked local directory - can't generate a BUCK file for it."

-- | The buildable component names for one elaborated node - either the
-- single component 'elabComponentName' itself names (per-component
-- elaboration, @ElabComponent@), or *every* buildable component of the
-- whole package it configured (whole-package elaboration,
-- @ElabPackage@ - see 'elabComponentName's own haddock, "there could be
-- more, but default this": one @configureFinal@ call in that mode
-- genuinely produces a 'ComponentLocalBuildInfo' for every component of
-- the package internally, regardless of which single one
-- 'elabComponentName' defaults to).
componentNamesFor :: ElaboratedConfiguredPackage -> PackageDescription -> [ComponentName]
componentNamesFor elab pkgDesc = case elabPkgOrComp elab of
  ElabComponent _ -> maybeToList (elabComponentName elab)
  ElabPackage _ -> [componentName comp | comp <- PD.pkgBuildableComponents pkgDesc]

-- | A package that buck2 builds from source.
data BuiltPackage = BuiltPackage
  { bpDir :: FilePath
  , bpDescription :: PackageDescription
  -- ^ Of the whole package.
  , bpInProject :: Bool
  -- ^ A package of the project, as opposed to a dependency that is built
  -- like one.
  , bpCustomSetup :: Bool
  -- ^ A package with @build-type: Custom@ that is built as if it didn't
  -- (see 'translateCustomSetups'): 'bpDescription' has the build type it is
  -- built as.
  , bpPackageSet :: Maybe String
  -- ^ The later stage that the package is of, if it is of one (see
  -- "Distribution.Client.Buck2.LaterStage").
  }

-- | For @--enable-custom-setup@: the plan, with each package that buck2
-- builds and that has @build-type: Custom@ built as if it had @build-type:
-- Configure@ if it has a @configure@ script, or @Simple@ if not (as Hadrian
-- does), and the packages that are. Their @Setup.hs@ isn't run, so whatever
-- it does is up to the project.
translateCustomSetups :: Verbosity -> DependencyMode -> DistDirLayout -> ElaboratedInstallPlan -> IO (ElaboratedInstallPlan, Set PackageId)
translateCustomSetups verbosity mode distDirLayout plan = do
  pkgs <- traverse translate (InstallPlan.toList plan)
  let translated = Map.fromList (mapMaybe snd pkgs)
  for_ (Map.toList translated) $ uncurry (warnCustomSetup verbosity)
  return (InstallPlan.new (InstallPlan.planIndepGoals plan) (Graph.fromDistinctList (map fst pkgs)), Map.keysSet translated)
  where
    translate pkg = case pkg of
      InstallPlan.Configured elab -> translateElab InstallPlan.Configured elab
      -- With --source-deps, a dependency that an earlier build put in the
      -- cabal store is in the plan as installed. buck2 still builds it from
      -- source, so it has to be translated too.
      InstallPlan.Installed elab -> translateElab InstallPlan.Installed elab
      InstallPlan.PreExisting{} -> return (pkg, Nothing)
    translateElab con elab
      | isBuiltLocally mode elab
      , PD.buildType desc == PD.Custom = do
          dir <- packageSourceDir verbosity distDirLayout elab
          buildType <- customSetupBuildType dir
          return (con elab{elabPkgDescription = desc{PD.buildTypeRaw = Just buildType}}, Just (packageId elab, buildType))
      | otherwise = return (con elab, Nothing)
      where
        desc = elabPkgDescription elab

-- | The build type that a package with @build-type: Custom@ in a directory is
-- built as, with @--enable-custom-setup@: see 'translateCustomSetups'.
customSetupBuildType :: FilePath -> IO PD.BuildType
customSetupBuildType dir = do
  hasConfigure <- doesFileExist (dir </> "configure")
  return (if hasConfigure then PD.Configure else PD.Simple)

warnCustomSetup :: Verbosity -> PackageId -> PD.BuildType -> IO ()
warnCustomSetup verbosity pkgId buildType =
  warn verbosity $
    "cabal buck2: building "
      ++ prettyShow pkgId
      ++ " as if it had build-type: "
      ++ prettyShow buildType
      ++ " (--enable-custom-setup), so its Setup.hs isn't run"

-- | Every package buck2 builds from source. Per-component elaboration gives
-- each such package one 'ElaboratedConfiguredPackage' per component, all
-- sharing the same directory and 'PackageDescription', so there is one
-- entry per directory here.
builtLocalPackages :: Verbosity -> DependencyMode -> DistDirLayout -> Set PackageId -> ElaboratedInstallPlan -> IO [BuiltPackage]
builtLocalPackages verbosity mode distDirLayout customSetups plan = do
  pkgs <-
    fmap (nubBy ((==) `on` bpDir)) . sequenceA $
      [ do
        dir <- packageSourceDir verbosity distDirLayout elab
        return
          BuiltPackage
            { bpDir = dir
            , bpDescription = elabPkgDescription elab
            , bpInProject = elabLocalToProject elab
            , bpCustomSetup = packageId elab `Set.member` customSetups
            , bpPackageSet = Nothing
            }
      | elab <- builtLocalElabs mode plan
      ]
  -- Everything that refers to a package does so by its name (a dependency in
  -- a .cabal file is one), so two versions of one package can't both be
  -- built: a component would be given the wrong one.
  let versionsOf = Map.fromListWith (++) [(PD.package (bpDescription pkg), [bpDir pkg]) | pkg <- pkgs]
      byName = Map.fromListWith (++) [(packageName pkgId, [pkgId]) | pkgId <- Map.keys versionsOf]
      duplicates = [map prettyShow ids | ids@(_ : _ : _) <- Map.elems byName]
  unless (null duplicates) $
    die' verbosity $
      unlines $
        "cabal buck2: the build plan needs more than one version of some packages, which --source-deps can't build:"
          : ["  " ++ intercalate ", " ids | ids <- duplicates]
  removeStaleSources verbosity distDirLayout (map bpDir pkgs)
  return pkgs

-- | Remove the unpacked sources of packages that an earlier run built with
-- buck2 but this one doesn't: their generated @BUCK@ files would otherwise
-- still be part of @//...@, referring to packages that are no longer there.
removeStaleSources :: Verbosity -> DistDirLayout -> [FilePath] -> IO ()
removeStaleSources verbosity distDirLayout current = do
  let root = distUnpackedSrcRootDirectory distDirLayout
  rootExists <- doesDirectoryExist root
  when rootExists $ do
    entries <- map (root </>) <$> listDirectory root
    for_ entries $ \dir -> do
      generated <- doesFileExist (dir </> "BUCK.cabal.bzl")
      when (generated && dir `notElem` current) $ do
        info verbosity $ "cabal buck2: removing " ++ dir ++ ", which is no longer in the build plan"
        removeDirectoryRecursive dir

-- | The target of an executable, test-suite or benchmark, given the suffix for
-- its kind. Cabal allows one to have the name of its package, which is also
-- the name of the target of the package's main library.
nonLibraryTargetName :: String -> PackageDescription -> UnqualComponentName -> String
nonLibraryTargetName suffix desc component
  | name == unPackageName (packageName desc) && isJust (PD.library desc) = name ++ suffix
  | otherwise = name
  where
    name = unUnqualComponentName component

-- | A directory relative to the project root, @.@ for the root itself. The
-- directory is as @cabal.project@ names it, so it may be relative already,
-- with a @.\/@ in front (@packages: .\/foo@) that a buck2 label can't have.
rootRelativeDir :: FilePath -> FilePath -> FilePath
rootRelativeDir projectRoot dir = case makeRelative projectRoot (normalise dir) of
  "" -> "."
  rel -> rel

-- | A preprocessor that buck2 builds, as the target that is the executable
-- and the one that holds the files it reads when it runs (its templates).
data ToolTarget = ToolTarget
  { toolLabel :: String
  , toolData :: Maybe (String, String)
  -- ^ The environment variable the tool finds its data directory by, and
  -- the target that is that directory.
  }

-- | The targets of @alex@ and @happy@, when they are among the packages built
-- from source: the rules that preprocess @.x@ and @.y@ files run those
-- instead of one in the cabal store.
localToolTargets :: FilePath -> [BuiltPackage] -> Map String ToolTarget
localToolTargets projectRoot pkgs =
  Map.fromList
    [ (tool, ToolTarget{toolLabel = label pkg (nonLibraryTargetName "-exe" desc (PD.exeName exe)), toolData = dataFor (packageName desc : map depPkgName (PD.targetBuildDepends (PD.buildInfo exe)))})
    | pkg <- pkgs
    , let desc = bpDescription pkg
    , tool <- ["alex", "happy"]
    , prettyShow (packageName desc) == tool
    , exe <- take 1 [e | e <- PD.executables desc, unUnqualComponentName (PD.exeName e) == tool]
    ]
  where
    label pkg name = "//" ++ dirPart (rootRelativeDir projectRoot (bpDir pkg)) ++ ":" ++ name
    dirPart dir = if dir == "." then "" else dir
    -- The tool's templates are the data files of its own package or, as
    -- with happy, of the library it is the front end of.
    dataFor names =
      listToMaybe
        [ (map underscore name ++ "_datadir", label pkg (name ++ "-data"))
        | pkg <- pkgs
        , let desc = bpDescription pkg
              name = prettyShow (packageName desc)
        , not (null (PD.dataFiles desc))
        , packageName desc `elem` names
        ]
    underscore c = if c == '-' then '_' else c

-- | The executable of each package built from source that some component
-- needs as a @build-tool-depends:@, with its target. These are also given the
-- name that such a tool has when it is installed (see "Prebuilt"), which is
-- what a hand-written rule refers to.
localBuildTools :: FilePath -> [BuiltPackage] -> Map String String
localBuildTools projectRoot pkgs =
  Map.fromList
    [ (name, "root//" ++ dirPart (rootRelativeDir projectRoot (bpDir pkg)) ++ ":" ++ nonLibraryTargetName "-exe" desc (PD.exeName exe))
    | pkg <- pkgs
    , let desc = bpDescription pkg
    , exe <- PD.executables desc
    , let name = unUnqualComponentName (PD.exeName exe)
    , (packageName desc, PD.exeName exe) `elem` wantedBuildTools pkgs
    ]
  where
    dirPart dir = if dir == "." then "" else dir

-- | Every @pkg:exe@ named in any component's @build-tool-depends:@ across
-- the given packages.
wantedBuildTools :: [BuiltPackage] -> [(PackageName, UnqualComponentName)]
wantedBuildTools pkgs =
  ordNub
    [ (pn, exeName)
    | pkg <- pkgs
    , comp <- PD.pkgBuildableComponents (bpDescription pkg)
    , ExeDependency pn exeName _ <- PD.buildToolDepends (componentBuildInfo comp)
    ]

-- | Which packages' data-files each package built from source may need.
--
-- The result maps the name of each package to the packages that have
-- @data-files:@, out of that package itself and all the packages it depends
-- on, directly or indirectly, that are also built from source. Code from any
-- of those packages can end up running in one of this package's components,
-- and its @Paths_\<pkg\>@ module needs to be told where its data-files are.
-- Packages with no data-files are left out.
--
-- This only applies to locally-built packages: prebuilt packages are
-- assumed to have their data-files installed where their
-- @Paths_\<pkg\>@ modules already look.
--
-- This works per package rather than per component, so a library is also
-- given the data-files of a package that only its test-suite depends on.
-- That does no harm: at worst a compile gets an environment variable, and an
-- input, that it doesn't use.
packagesWithData :: [BuiltPackage] -> Map String [String]
packagesWithData pkgs =
  Map.fromList
    [ (prettyShow name, wanted)
    | name <- Map.keys descriptions
    , let wanted = [prettyShow dep | dep <- Set.toList (reachable Set.empty [name]), hasData dep]
    , not (null wanted)
    ]
  where
    descriptions = Map.fromList [(packageName (bpDescription pkg), bpDescription pkg) | pkg <- pkgs]
    hasData name = maybe False (not . null . PD.dataFiles) (Map.lookup name descriptions)
    reachable seen [] = seen
    reachable seen (name : rest) = case Map.lookup name descriptions of
      Just desc | not (Set.member name seen) -> reachable (Set.insert name seen) (dependencies desc ++ rest)
      _ -> reachable seen rest
    dependencies desc =
      [ depPkgName dep
      | comp <- PD.pkgBuildableComponents desc
      , dep <- PD.targetBuildDepends (componentBuildInfo comp)
      ]

-- | The project's @test-options:@ for each test-suite that has any - only
-- the elaborated package knows them (they aren't part of the @.cabal@ file
-- or the 'LocalBuildInfo').
projectTestOptions :: DependencyMode -> ElaboratedInstallPlan -> Map (PackageName, ComponentName) [PathTemplate]
projectTestOptions mode plan =
  Map.fromList
    [ ((packageName elab, cname), elabTestTestOptions elab)
    | elab <- builtLocalElabs mode plan
    , not (null (elabTestTestOptions elab))
    , cname@CTestName{} <- componentNamesFor elab (elabPkgDescription elab)
    ]
