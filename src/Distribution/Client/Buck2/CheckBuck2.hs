-- | Checking that the @buck2@ on the PATH is the release that the prelude in
-- @buck2\/@ is for.
--
-- The buck2 binary and its prelude change together: a new release of buck2
-- can remove a builtin function that an older prelude calls, and a new
-- prelude can call one that an older buck2 doesn't have. buck2 then fails
-- while it loads the prelude, with an error that doesn't say why. So each
-- release of @cabal-buck2@ uses one release of buck2, which @version.bzl@ in
-- @buck2\/@ names, and @cabal buck2@ warns if the buck2 on the PATH is a
-- different one.
module Distribution.Client.Buck2.CheckBuck2
  ( Buck2Pin (..)
  , checkBuck2
  , parseBuck2Pin
  , buck2VersionOf
  , ghcupVersion
  ) where

import Distribution.Client.Compat.Prelude
import Prelude ()

import Control.Exception (try)
import Data.List (stripPrefix)
import qualified Data.Map as Map
import System.Directory (doesFileExist, findExecutable)
import System.FilePath ((</>))
import System.Process (readProcessWithExitCode)

import Distribution.Simple.Utils (warn)

-- | The release of buck2 that a prelude is for, from its @version.bzl@.
data Buck2Pin = Buck2Pin
  { bpRelease :: String
  -- ^ The name of the release, such as @2026-12-01@.
  , bpVersion :: String
  -- ^ What the release's binary prints for @buck2 --version@, after
  -- @buck2@, such as @2026-11-30-18eb3682be53f039c676bf68b76db91d7fda9afb@.
  }
  deriving (Eq, Show)

-- | The 'Buck2Pin' that the contents of a @version.bzl@ give, if they give
-- one. Each value is on a line of its own, such as
-- @BUCK2_RELEASE = "2026-12-01"@.
parseBuck2Pin :: String -> Maybe Buck2Pin
parseBuck2Pin contents =
  Buck2Pin <$> value "BUCK2_RELEASE" <*> value "BUCK2_VERSION"
  where
    values =
      Map.fromList
        [ (name, takeWhile (/= '"') str)
        | l <- lines contents
        , (name, rest) <- [break (== ' ') l]
        , Just str <- [stripPrefix " = \"" rest]
        ]
    value name = Map.lookup name values

-- | The version in what @buck2 --version@ prints, such as
-- @2026-11-30-18eb3682be53f039c676bf68b76db91d7fda9afb@ in
-- @buck2 2026-11-30-18eb3682be53f039c676bf68b76db91d7fda9afb@.
buck2VersionOf :: String -> Maybe String
buck2VersionOf out = case words out of
  ["buck2", v] -> Just v
  _ -> Nothing

-- | The version that ghcup gives a buck2 release: @2026.12.1@ for the
-- release @2026-12-01@.
ghcupVersion :: String -> String
ghcupVersion release = intercalate "." (map dropZeros (splitOn release))
  where
    splitOn s = case break (== '-') s of
      (part, []) -> [part]
      (part, _ : rest) -> part : splitOn rest
    dropZeros part = case dropWhile (== '0') part of
      [] -> "0"
      digits -> digits

-- | Warn if the @buck2@ on the PATH isn't the release that the prelude in the
-- given @buck2\/@ directory is for.
--
-- This only warns, and never stops @cabal buck2@. A release close to the
-- prelude's often works too, and the user may need a different buck2 for
-- another project. @cabal buck2@ doesn't run buck2 itself, so a missing buck2
-- only gets a warning as well. A @version.bzl@ that doesn't name a release
-- of buck2 is left alone.
checkBuck2 :: Verbosity -> FilePath -> IO ()
checkBuck2 verbosity buck2Dir = do
  let versionFile = buck2Dir </> "version.bzl"
  exists <- doesFileExist versionFile
  pin <- if exists then parseBuck2Pin <$> readFile versionFile else return Nothing
  for_ pin $ \p -> do
    found <- findExecutable "buck2"
    case found of
      Nothing ->
        warn verbosity $
          unlines $
            ["cabal buck2: buck2 isn't on the PATH, and you need it to build the project.", ""]
              ++ howToInstall p
      Just path -> do
        out <- try (readProcessWithExitCode path ["--version"] "")
        case out of
          Left (e :: SomeException) ->
            warn verbosity ("cabal buck2: can't run " ++ path ++ " --version to check which release of buck2 it is: " ++ displayException e)
          Right (_, stdout, _)
            | buck2VersionOf stdout == Just (bpVersion p) -> return ()
            | otherwise ->
                warn verbosity $
                  unlines $
                    [ "cabal buck2: " ++ path ++ " is " ++ trim stdout ++ ", but this release of cabal-buck2 uses buck2 release " ++ bpRelease p ++ "."
                    , ""
                    , "A different release of buck2 may fail while it loads the prelude in buck2/, with an error such as \"Variable `warning` not found\"."
                    , ""
                    ]
                      ++ howToInstall p
  where
    howToInstall p =
      [ "Install buck2 release " ++ bpRelease p ++ " with ghcup 0.2.7.1 or later. ghcup has buck2 in its 3rdparty release channel, which the first command adds:"
      , ""
      , "    ghcup config add-release-channel 3rdparty"
      , "    ghcup install buck2 " ++ ghcupVersion (bpRelease p) ++ " --set"
      , ""
      , "or download it from https://github.com/facebook/buck2/releases/tag/" ++ bpRelease p
      ]

    trim = reverse . dropWhile isSpace . reverse . dropWhile isSpace
