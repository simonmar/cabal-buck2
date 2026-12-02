-- | Which packages of a project @cabal buck2@ builds from source with buck2
-- (rather than leaving to cabal), and facts about them that come from the
-- build plan rather than from their @.cabal@ files.
module Distribution.Client.Buck2.LocalPackages
  ( DependencyMode (..)
  , isBuiltLocally
  , builtLocalUnits
  , prebuiltUnits
  , BuiltPackage (..)
  , builtLocalPackages
  , rootRelativeDir
  , nonLibraryTargetName
  , ToolTarget (..)
  , localToolTargets
  , localBuildTools
  , wantedBuildTools
  , packagesWithData
  ) where

import Distribution.Client.Compat.Prelude
import Prelude ()

import qualified Data.Map as Map
import qualified Data.Set as Set
import System.Directory (doesDirectoryExist, doesFileExist, listDirectory, removeDirectoryRecursive)
import System.FilePath (makeRelative, normalise, (</>))

import Distribution.Client.DistDirLayout (DistDirLayout (distUnpackedSrcDirectory, distUnpackedSrcRootDirectory))
import Distribution.Types.UnitId (UnitId)

import Distribution.Package (PackageId, PackageName, packageName, unPackageName)
import Distribution.PackageDescription (PackageDescription)
import qualified Distribution.PackageDescription as PD
import Distribution.Simple.Utils (die', info, ordNub)
import Distribution.Types.Component (componentBuildInfo)
import Distribution.Types.Dependency (depPkgName)
import Distribution.Types.ExeDependency (ExeDependency (..))
import Distribution.Types.UnqualComponentName (UnqualComponentName, unUnqualComponentName)

import Distribution.Client.Buck2.Plan (PackageSource (..), Plan (..), Unit (..), UnitStyle (..), lookupUnit)

-- | Does buck2 (rather than cabal) build this unit from source? True for
-- every package of the project, and for every other package that cabal
-- builds in place because it depends on one. Such a package must be built by
-- buck2 from source too, or the build would have two incompatible versions
-- of the package of the project that it depends on. A real-world example is
-- hackage-security in the cabal project, which is not a package of the
-- project but depends on Cabal-syntax, which is.
--
-- With 'DependenciesFromSource' that is every package that GHC doesn't come
-- with: the dependencies are unpacked from their tarballs and built like the
-- project's own packages, and nothing is left to the cabal store.
isBuiltLocally :: DependencyMode -> Unit -> Bool
isBuiltLocally DependenciesFromSource unit = isJust (unitStyle unit)
isBuiltLocally DependenciesFromStore unit = unitStyle unit `elem` [Just Local, Just Inplace]

-- | The units that buck2 builds from source, out of those that were
-- configured: those that 'isBuiltLocally' says it does, that the project's
-- packages need to be built or to be built with. A package that is only a
-- dependency of a package's @Setup.hs@ (@setup-depends@) is not needed, as
-- nothing here runs a @Setup.hs@.
builtLocalUnits :: DependencyMode -> Set UnitId -> Plan -> [Unit]
builtLocalUnits mode configured plan =
  [ unit
  | unit <- planUnits plan
  , unitId unit `Set.member` configured
  , isBuiltLocally mode unit
  , unitId unit `Set.member` needed
  ]
  where
    needed = closure Set.empty [unitId unit | unit <- planUnits plan, unitStyle unit == Just Local]
    closure seen [] = seen
    closure seen (uid : rest)
      | uid `Set.member` seen = closure seen rest
      | otherwise = case lookupUnit plan uid of
          Just unit -> closure (Set.insert uid seen) (unitDepends unit ++ unitExeDepends unit ++ rest)
          Nothing -> closure (Set.insert uid seen) rest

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
-- packages. Nor are the libraries that buck2 builds itself.
prebuiltUnits :: Plan -> [Unit] -> Set.Set UnitId
prebuiltUnits plan built = closure Set.empty (concatMap unitDepends built) `Set.difference` Set.fromList (map unitId built)
  where
    closure seen [] = seen
    closure seen (uid : rest)
      | uid `Set.member` seen = closure seen rest
      | otherwise = closure (Set.insert uid seen) (maybe [] unitDepends (lookupUnit plan uid) ++ rest)

-- | How the dependencies of the project are built.
data DependencyMode
  = -- | By cabal, into its store, which the buck2 build then uses.
    DependenciesFromStore
  | -- | By buck2, like the project's own packages.
    DependenciesFromSource
  deriving (Eq)

-- | The directory on disk that holds the source of a package that buck2
-- builds from source. For a package of the project, that is always a local
-- directory. Any other package was unpacked from its tarball to
-- 'distUnpackedSrcDirectory', by cabal when it configured the package.
--
-- That includes a @source-repository-package@. cabal makes an sdist tarball
-- of the package in the checkout, and unpacks that like any other tarball.
packageSourceDir :: Verbosity -> DistDirLayout -> Unit -> IO FilePath
packageSourceDir verbosity distDirLayout unit = case unitSource unit of
  Just (LocalDirectory dir) -> return dir
  _ | unitStyle unit == Just Local -> unsupported
  Just Unpacked -> return (distUnpackedSrcDirectory distDirLayout (unitPackageId unit))
  Nothing -> unsupported
  where
    unsupported =
      die' verbosity $
        "cabal buck2: local package "
          ++ prettyShow (unitPackageId unit)
          ++ " isn't an unpacked local directory - can't generate a BUCK file for it."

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
  -- (see 'Distribution.Client.Buck2.Configure.configureProject'):
  -- 'bpDescription' has the build type it is built as.
  }

-- | Every package buck2 builds from source. A package can have one unit for
-- each of its components, all with the same directory and
-- 'PackageDescription', so there is one entry per directory here.
builtLocalPackages
  :: Verbosity
  -> DistDirLayout
  -> Set PackageId
  -- ^ The packages that @--enable-custom-setup@ changed the build type of.
  -> Map PackageId PackageDescription
  -> [Unit]
  -> IO [BuiltPackage]
builtLocalPackages verbosity distDirLayout customSetups descriptions units = do
  pkgs <-
    fmap (nubBy ((==) `on` bpDir)) . sequenceA $
      [ do
        dir <- packageSourceDir verbosity distDirLayout unit
        desc <-
          maybe (die' verbosity ("cabal buck2: no package description for " ++ prettyShow pkgId)) return $
            Map.lookup pkgId descriptions
        return
          BuiltPackage
            { bpDir = dir
            , bpDescription = desc
            , bpInProject = unitStyle unit == Just Local
            , bpCustomSetup = pkgId `Set.member` customSetups
            }
      | unit <- units
      , let pkgId = unitPackageId unit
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
