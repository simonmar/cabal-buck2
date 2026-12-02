{-# LANGUAGE OverloadedStrings #-}

-- | The build plan, as cabal describes it in @plan.json@.
--
-- Cabal writes @plan.json@ whenever it makes the plan for a project. It has
-- every unit of the plan, whether or not the targets need it: a benchmark
-- that isn't enabled can be there, for example. Which units were configured
-- comes from "Distribution.Client.Buck2.Configure".
module Distribution.Client.Buck2.Plan
  ( Plan (..)
  , PackageDb (..)
  , Unit (..)
  , UnitStyle (..)
  , readPlan
  , readPlanUnits
  , lookupUnit
  , planGlobalDb
  , planStoreDb
  , parsecField
  , parsecList
  , parsecValue
  ) where

import Distribution.Client.Compat.Prelude
import Prelude ()

import Data.Aeson ((.!=), (.:), (.:?))
import qualified Data.Aeson as Aeson
import qualified Data.Aeson.Key as Key
import qualified Data.Aeson.KeyMap as KeyMap
import qualified Data.Aeson.Types as Aeson
import qualified Data.Map as Map
import qualified Data.Set as Set

import Distribution.Compiler (AbiTag (..), CompilerId)
import Distribution.Package (PackageId, PackageIdentifier (..), mkPackageName)
import Distribution.Simple.Utils (die')
import Distribution.System (Platform (..))
import Distribution.Types.BuildType (BuildType)
import Distribution.Types.ComponentName (ComponentName)
import Distribution.Types.UnitId (UnitId, mkUnitId)

data Plan = Plan
  { planCompilerId :: CompilerId
  , planCompilerAbi :: AbiTag
  , planPlatform :: Platform
  , planPackageDbs :: [PackageDb]
  -- ^ The package dbs that the store's packages are built with: GHC's global
  -- one first and the store's last.
  , planPrograms :: Map String FilePath
  -- ^ The paths of the programs that cabal configured, such as @ghc@ and
  -- @hsc2hs@, by name.
  , planUnits :: [Unit]
  -- ^ In the order of @plan.json@, which puts each unit after its
  -- dependencies.
  , planUnitIndex :: Map UnitId Unit
  }

data PackageDb = PackageDb
  { dbType :: String
  -- ^ @global@, @user@ or @specific@.
  , dbPath :: Maybe FilePath
  }

-- | How a unit is built.
data UnitStyle
  = -- | Into the store.
    Global
  | -- | In place, because it is a package of the project.
    Local
  | -- | In place, because it depends on a package of the project.
    Inplace
  deriving (Eq)

data Unit = Unit
  { unitId :: UnitId
  , unitPackageId :: PackageId
  , unitStyle :: Maybe UnitStyle
  -- ^ 'Nothing' for a package that comes with GHC.
  , unitBuildType :: Maybe BuildType
  -- ^ The build type that the package's @.cabal@ file gives. It is
  -- 'Nothing' for a package that comes with GHC.
  , unitDistDir :: Maybe FilePath
  , unitSrcDir :: Maybe FilePath
  -- ^ For a unit that is built in place, the directory that it is built
  -- from. A package that isn't in a local directory is unpacked there.
  , unitBuildInfo :: Maybe FilePath
  -- ^ Where Cabal writes the unit's @build-info.json@.
  , unitComponents :: [ComponentName]
  -- ^ The unit's component. A package that is built as a whole, as one with
  -- a @Custom@ build type is, has all of its components in one unit.
  , unitWholePackage :: Bool
  , unitDepends :: [UnitId]
  -- ^ The libraries that the unit's components depend on. For a whole
  -- package, this doesn't include what its @Setup.hs@ depends on.
  , unitExeDepends :: [UnitId]
  , unitBinFile :: Maybe FilePath
  -- ^ For an executable, test-suite or benchmark, where its binary is.
  , unitProgramOptions :: Map String [String]
  -- ^ The arguments that the project gives to each program for the unit,
  -- such as the @ghc-options@ of the package's stanza in @cabal.project@.
  , unitTestOptions :: [String]
  -- ^ The @test-options@ that the project gives the unit, as templates with
  -- variables such as @$test-suite@ in them.
  }

readPlan :: Verbosity -> FilePath -> IO Plan
readPlan verbosity file =
  either (\err -> die' verbosity ("cabal buck2: can't read " ++ file ++ ": " ++ err)) return
    =<< Aeson.eitherDecodeFileStrict' file

-- | The units of the plan that the most recent cabal command needed, from
-- the @plan-targets.json@ that cabal writes next to @plan.json@. These are
-- its targets and every unit that they need. @plan.json@ itself has every
-- unit of the project's plan, whatever the command's targets were.
readPlanUnits :: Verbosity -> FilePath -> IO (Set UnitId)
readPlanUnits verbosity file = do
  decoded <- Aeson.eitherDecodeFileStrict' file
  either (\err -> die' verbosity ("cabal buck2: can't read " ++ file ++ ": " ++ err)) return $
    Aeson.parseEither units =<< decoded
  where
    units = Aeson.withObject "plan-targets.json" $ \o -> Set.fromList . map mkUnitId <$> o .: "units"

lookupUnit :: Plan -> UnitId -> Maybe Unit
lookupUnit plan uid = Map.lookup uid (planUnitIndex plan)

-- | GHC's global package db.
planGlobalDb :: Plan -> Maybe FilePath
planGlobalDb plan = listToMaybe [path | PackageDb "global" (Just path) <- planPackageDbs plan]

-- | The store's package db, which is the last of the package dbs. Any
-- others that the user gave come before it.
planStoreDb :: Plan -> Maybe FilePath
planStoreDb plan = listToMaybe (reverse [path | PackageDb "specific" (Just path) <- planPackageDbs plan])

instance Aeson.FromJSON Plan where
  parseJSON = Aeson.withObject "plan.json" $ \o -> do
    compilerId <- parsecField o "compiler-id"
    abi <- o .:? "compiler-abi" .!= ""
    os <- parsecField o "os"
    arch <- parsecField o "arch"
    dbs <- traverse packageDb =<< o .:? "package-dbs" .!= []
    programs <- traverse (Aeson.withObject "program" (.: "path")) =<< o .:? "programs" .!= Map.empty
    units <- o .: "install-plan"
    return
      Plan
        { planCompilerId = compilerId
        , planCompilerAbi = if null abi then NoAbiTag else AbiTag abi
        , planPlatform = Platform arch os
        , planPackageDbs = dbs
        , planPrograms = programs
        , planUnits = units
        , planUnitIndex = Map.fromList [(unitId u, u) | u <- units]
        }
    where
      packageDb = Aeson.withObject "package db" $ \db -> PackageDb <$> db .: "type" <*> db .:? "path"

instance Aeson.FromJSON Unit where
  parseJSON = Aeson.withObject "unit" $ \o -> do
    uid <- mkUnitId <$> o .: "id"
    name <- o .: "pkg-name"
    version <- parsecField o "pkg-version"
    unitType <- o .: "type"
    style <- case unitType :: String of
      "pre-existing" -> return Nothing
      _ ->
        o .: "style" >>= \s -> case s :: String of
          "global" -> return (Just Global)
          "local" -> return (Just Local)
          "inplace" -> return (Just Inplace)
          _ -> fail ("unknown style " ++ show s)
    buildType <- traverse (parsecValue "build-type") =<< o .:? "build-type"
    distDir <- o .:? "dist-dir"
    srcDir <- o .:? "src-dir"
    buildInfo <- o .:? "build-info"
    component <- traverse (parsecValue "component-name") =<< o .:? "component-name"
    components <- o .:? "components"
    (names, depends, exeDepends) <- case (component, components) of
      (Just c, _) -> (,,) [c] <$> unitIds o "depends" <*> unitIds o "exe-depends"
      (Nothing, Just cs) -> do
        -- The @setup@ component, which is the package's @Setup.hs@, isn't a
        -- component of the package.
        parts <-
          sequenceA
            [ (,,) <$> parsecValue "components" (Key.toString key) <*> unitIds c "depends" <*> unitIds c "exe-depends"
            | (key, value) <- KeyMap.toList cs
            , key /= "setup"
            , Aeson.Object c <- [value]
            ]
        return ([n | (n, _, _) <- parts], concat [d | (_, d, _) <- parts], concat [e | (_, _, e) <- parts])
      (Nothing, Nothing) -> (,,) [] <$> unitIds o "depends" <*> pure []
    settings <- o .:? "build-settings"
    programOptions <- maybe (return Map.empty) (\s -> s .:? "program-options" .!= Map.empty) settings
    testOptions <- maybe (return []) (\s -> s .:? "test-options" .!= []) settings
    binFile <- o .:? "bin-file"
    return
      Unit
        { unitId = uid
        , unitPackageId = PackageIdentifier (mkPackageName name) version
        , unitStyle = style
        , unitBuildType = buildType
        , unitDistDir = distDir
        , unitSrcDir = srcDir
        , unitBuildInfo = buildInfo
        , unitComponents = names
        , unitWholePackage = isNothing component && isJust components
        , unitDepends = depends
        , unitExeDepends = exeDepends
        , unitBinFile = binFile
        , unitProgramOptions = programOptions
        , unitTestOptions = testOptions
        }
    where
      unitIds obj key = map mkUnitId <$> obj .:? key .!= []

-- | A field whose value is a string in the syntax of the @.cabal@ file.
parsecField :: Parsec a => Aeson.Object -> Aeson.Key -> Aeson.Parser a
parsecField o key = parsecValue (Key.toString key) =<< o .: key

-- | A field whose value is a list of strings, each in the syntax of the
-- @.cabal@ file.
parsecList :: Parsec a => Aeson.Object -> Aeson.Key -> Aeson.Parser [a]
parsecList o key = traverse (parsecValue (Key.toString key)) =<< o .: key

parsecValue :: Parsec a => String -> String -> Aeson.Parser a
parsecValue what s = either (\err -> fail (what ++ ": can't read " ++ show s ++ ": " ++ err)) return (eitherParsec s)
