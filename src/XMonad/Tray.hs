-----------------------------------------------------------------------------
-- |
-- Module      :  XMonad.Tray
-- License     :  BSD3-style (see LICENSE)
--
-- Stability   :  unstable
-- Portability :  not portable, uses stalonetray and an X11 status bar
--
-- Native support for the @stalonetray@ system tray.
--
-- The tray is pinned to a dock window (by default @xmobar@): it is
-- positioned on top of one end of the bar, kept stacked directly above
-- the bar in the X stacking order, hidden whenever the bar is hidden,
-- and (optionally) hidden while a fullscreen window is visible on the
-- bar's screen.
--
-- Usage, in @xmonad.hs@:
--
-- > import XMonad
-- > import XMonad.Tray
-- >
-- > main = xmonad $ withStaloneTray def $ def { ... }
--
-- or with some options changed:
--
-- > main = xmonad $ withStaloneTray def { trayIconSize   = 18
-- >                                     , trayBackground = "#1d2021"
-- >                                     , trayOffset     = 4
-- >                                     } myConfig
--
-- Leave enough empty space at the matching end of the bar (for example
-- with padding in xmobar's @template@) so the tray does not cover any
-- text.
--
-- 'withStaloneTray' starts @stalonetray@ itself (only if it is not already
-- running), so remove any @trayer@ or @stalonetray@ line from your
-- startup scripts.  Set 'traySpawn' to 'False' to start it yourself.
--
-- Fullscreen auto-hiding reacts to windows floated over the whole screen
-- and to windows with @_NET_WM_STATE_FULLSCREEN@ set.  Core xmonad ignores
-- applications' own fullscreen requests, so add @ewmhFullscreen . ewmh@
-- (from xmonad-contrib) for browsers and video players to trigger it.
--
-- = NixOS
--
-- Build xmonad from a fork containing this module with the flake's
-- NixOS module.  In the system @flake.nix@:
--
-- > inputs.xmonad.url = "github:vajradevam/xmonad/stalonetray-tray";
-- > inputs.xmonad.inputs.nixpkgs.follows = "nixpkgs";
--
-- and in the @nixosSystem@ modules:
--
-- > xmonad.nixosModule
-- > ({ pkgs, ... }: {
-- >   services.xserver.windowManager.xmonad = {
-- >     enable                 = true;
-- >     enableContribAndExtras = true;  -- contrib is rebuilt against the fork
-- >     flake.enable           = true;  -- use xmonad from the input above
-- >     config                 = ./xmonad.hs;
-- >   };
-- >   # xmonad starts stalonetray itself, so it must be on PATH
-- >   environment.systemPackages = [ pkgs.stalonetray pkgs.xmobar ];
-- > })
--
-- then @sudo nixos-rebuild switch --flake .#\<host\>@ and log in again.
-- @nix flake update xmonad@ picks up new commits on the branch.
-----------------------------------------------------------------------------

module XMonad.Tray
    ( -- * Usage
      withStaloneTray
    , TrayConfig(..)
    , TrayAlign(..)
      -- * Building blocks
    , stalonetrayCommand
    , trayStartupHook
    , trayManageHook
    , trayEventHook
    , traySync
    ) where

import XMonad.Core
import XMonad.ManageHook (className, doIgnore, (-->), (=?))
import XMonad.Operations (pointScreen)
import qualified XMonad.StackSet as W

import Graphics.X11.Xlib
import Graphics.X11.Xlib.Extras

import Control.Monad (filterM, unless, when)
import Data.Bits ((.|.))
import Control.Monad.State (gets, modify)
import Control.Monad.Reader (asks)
import Data.Default.Class (Default(..))
import Data.List (find)
import Data.Maybe (fromMaybe, isJust, isNothing)
import Data.Monoid (All(..))
import Data.Typeable (cast, typeOf)
import Foreign.C.Types (CInt, CULong)
import qualified Data.Map as M

-- | Which end of the dock the tray is attached to.
data TrayAlign = AlignLeft | AlignRight
    deriving (Eq, Show, Read)

-- | Tray configuration.  Use 'def' and change the fields you need.
data TrayConfig = TrayConfig
    { trayClass       :: !String
      -- ^ @WM_CLASS@ instance or class name of the tray window
      --   (default @\"stalonetray\"@).
    , trayDockClass   :: !String
      -- ^ @WM_CLASS@ instance or class name of the dock the tray is attached to
      --   (default @\"xmobar\"@).
    , trayAlign       :: !TrayAlign
      -- ^ End of the dock to attach to (default 'AlignRight').
    , trayOffset      :: !Int
      -- ^ Gap in pixels between the dock's edge and the tray (default 0).
    , trayMatchHeight :: !Bool
      -- ^ Resize the tray to the dock's height.  When 'False' (the
      --   default) the tray is centred vertically on the dock instead.
    , trayAutoHide    :: !Bool
      -- ^ Hide the tray while a fullscreen window is visible on the
      --   dock's screen (default 'True').
    , traySpawn       :: !Bool
      -- ^ Start stalonetray from the startup hook if it is not
      --   already running (default 'True').
    , trayIconSize    :: !Int
      -- ^ Icon size passed to stalonetray (default 16).
    , trayBackground  :: !String
      -- ^ Background colour passed to stalonetray (default @\"#000000\"@).
    , trayExtraArgs   :: ![String]
      -- ^ Extra arguments for stalonetray, already shell-quoted.
    }

instance Default TrayConfig where
    def = TrayConfig
        { trayClass       = "stalonetray"
        , trayDockClass   = "xmobar"
        , trayAlign       = AlignRight
        , trayOffset      = 0
        , trayMatchHeight = False
        , trayAutoHide    = True
        , traySpawn       = True
        , trayIconSize    = 16
        , trayBackground  = "#000000"
        , trayExtraArgs   = []
        }

-- | Add stalonetray support to a config.  The hooks are appended to the
-- existing ones, so 'withStaloneTray' can be combined with other
-- config modifiers in any order.
withStaloneTray :: TrayConfig -> XConfig l -> XConfig l
withStaloneTray tc xc = xc
    { startupHook     = startupHook xc <> trayStartupHook tc
    , manageHook      = trayManageHook tc <> manageHook xc
    , handleEventHook = handleEventHook xc <> trayEventHook tc
    , logHook         = logHook xc <> traySync tc
    }

-- | The shell command used to start stalonetray.  xmonad positions and
-- stacks the window itself, so stalonetray reserves no screen space
-- (the dock already does) and starts with a dummy geometry.
stalonetrayCommand :: TrayConfig -> String
stalonetrayCommand tc = unwords $
    [ "stalonetray"
    , "--window-type", "dock"
    , "--window-strut", "none"
    , "--skip-taskbar"
    , "--sticky"
    , "--geometry", "1x1+0+0"
    , "--icon-size", show (trayIconSize tc)
    , "--slot-size", show (trayIconSize tc)
    , "--kludges", "force_icons_size"
    , "--grow-gravity", gravity
    , "--icon-gravity", iconGravity
    , "--background", shellQuote (trayBackground tc)
    ] ++ trayExtraArgs tc
  where
    (gravity, iconGravity) = case trayAlign tc of
        AlignRight -> ("E", "NE")
        AlignLeft  -> ("W", "NW")
    shellQuote s = "'" ++ concatMap (\c -> if c == '\'' then "'\\''" else [c]) s ++ "'"

------------------------------------------------------------------------
-- State

-- | Windows we are tracking.  Not persistent: after a restart both are
-- found again by scanning the window tree.
data TrayState = TrayState
    { tsTray :: !(Maybe Window)
    , tsDock :: !(Maybe Window)
    }

instance ExtensionClass TrayState where
    initialValue = TrayState Nothing Nothing

stateKey :: String
stateKey = show (typeOf (initialValue :: TrayState))

getTS :: X TrayState
getTS = do
    m <- gets extensibleState
    return $ case M.lookup stateKey m of
        Just (Right (StateExtension x)) -> fromMaybe initialValue (cast x)
        _                               -> initialValue

modifyTS :: (TrayState -> TrayState) -> X ()
modifyTS f = do
    s <- getTS
    modify $ \xs -> xs { extensibleState =
        M.insert stateKey (Right (StateExtension (f s))) (extensibleState xs) }

------------------------------------------------------------------------
-- Hooks

-- | Start stalonetray (if wanted and not already running), find the
-- tray and dock windows if they already exist, and position the tray.
trayStartupHook :: TrayConfig -> X ()
trayStartupHook tc = do
    when (traySpawn tc) $
        spawn $ "pgrep -x stalonetray >/dev/null 2>&1 || exec " ++ stalonetrayCommand tc
    withDisplay $ \d -> do
        root <- asks theRoot
        (_, _, ws) <- io $ queryTree d root
        classes <- mapM (\w -> (,) w <$> windowClass w) ws
        let firstOf c = fst <$> find ((c `elem`) . snd) classes
        modifyTS $ \_ -> TrayState (firstOf (trayClass tc)) (firstOf (trayDockClass tc))
    traySync tc

-- | Never manage the tray.  New tray windows are already caught by
-- 'trayEventHook'; this covers the windows xmonad adopts when it
-- restarts, which are managed before the startup hook runs.
trayManageHook :: TrayConfig -> ManageHook
trayManageHook tc = className =? trayClass tc --> doIgnore

-- | Event hook.  The tray window is never managed by xmonad: its map
-- request is handled here, and moves of the tray or the dock re-anchor
-- the tray.
trayEventHook :: TrayConfig -> Event -> X All
trayEventHook tc ev = case ev of
    MapRequestEvent { ev_window = w } -> do
        c <- windowClass w
        if trayClass tc `elem` c
            then do modifyTS $ \s -> s { tsTray = Just w }
                    traySync tc
                    return (All False)   -- do not manage it
            else return (All True)

    MapNotifyEvent { ev_window = w } -> do
        TrayState t dk <- getTS
        -- Mapping managed windows is frequent; only unmanaged ones can be
        -- the dock, so skip clients without any round trip to the server.
        managed <- gets (W.member w . windowset)
        if managed || Just w == t
            then return ()
            else if Just w == dk
                then traySync tc
                else do
                    c <- windowClass w
                    when (trayDockClass tc `elem` c) $ do
                        modifyTS $ \s -> s { tsDock = Just w }
                        traySync tc
        return (All True)

    UnmapEvent { ev_window = w } -> do
        dk <- tsDock <$> getTS
        when (Just w == dk) $ traySync tc
        return (All True)

    ConfigureEvent { ev_window = w } -> do
        TrayState t dk <- getTS
        when (Just w == t || Just w == dk) $ traySync tc
        return (All True)

    DestroyWindowEvent { ev_window = w } -> do
        TrayState t dk <- getTS
        when (Just w == t)  $ modifyTS $ \s -> s { tsTray = Nothing }
        when (Just w == dk) $ do
            modifyTS $ \s -> s { tsDock = Nothing }
            traySync tc
        return (All True)

    _ -> return (All True)

-- | Bring the tray in line with the dock and the current window set:
-- show or hide it, move it to the dock, and stack it directly above the
-- dock.  Runs from the log hook, so after every window set change.
traySync :: TrayConfig -> X ()
traySync tc = withDisplay $ \d -> do
    TrayState mt mdk <- getTS
    whenJust mt $ \t -> do
        mta <- attributes t
        case mta of
            Nothing -> modifyTS $ \s -> s { tsTray = Nothing }
            Just ta -> do
                dock <- case mdk of
                    Nothing -> return Nothing
                    Just dk -> fmap ((,) dk) <$> attributes dk
                when (isNothing dock && isJust mdk) $
                    modifyTS $ \s -> s { tsDock = Nothing }
                syncWith d tc t ta dock

syncWith :: Display -> TrayConfig -> Window -> WindowAttributes
         -> Maybe (Window, WindowAttributes) -> X ()
syncWith d tc t ta dock = do
    anchor <- case dock of
        Just (_, da) -> return $ Rectangle (fi $ wa_x da) (fi $ wa_y da)
                                           (fi $ wa_width da) (fi $ wa_height da)
        Nothing      -> do
            -- No dock: attach to the top edge of the current screen.
            Rectangle sx sy sw _ <- gets (screenRect . W.screenDetail . W.current . windowset)
            return $ Rectangle sx sy sw (fi $ wa_height ta)

    let dockShown = maybe True ((== waIsViewable) . wa_map_state . snd) dock
    fullscreen <- if trayAutoHide tc
                    then fullscreenOnScreenAt (rect_x anchor) (rect_y anchor)
                    else return False
    let visible = dockShown && not fullscreen
        isMapped = wa_map_state ta /= waIsUnmapped

    if not visible
        then when isMapped $ io $ unmapWindow d t
        else do
            let tw = fi (wa_width ta) :: Int
                th | trayMatchHeight tc = fi (rect_height anchor)
                   | otherwise          = fi (wa_height ta) :: Int
                ax = fi (rect_x anchor) :: Int
                aw = fi (rect_width anchor) :: Int
                x  = case trayAlign tc of
                        AlignRight -> ax + aw - tw - trayOffset tc
                        AlignLeft  -> ax + trayOffset tc
                y  = fi (rect_y anchor) + (fi (rect_height anchor) - th) `div` 2
            when (x /= fi (wa_x ta) || y /= fi (wa_y ta) || th /= fi (wa_height ta)) $
                io $ moveResizeWindow d t (fi x) (fi y) (fi tw) (fi th)
            whenJust (fst <$> dock) $ \dk -> do
                ok <- stackedRightAbove d dk t
                unless ok $ io $ configureWindow d t (xCWSibling .|. xCWStackMode) $
                    WindowChanges { wc_x = 0, wc_y = 0, wc_width = 0, wc_height = 0
                                  , wc_border_width = 0, wc_sibling = dk
                                  , wc_stack_mode = xAbove }
            unless isMapped $ io $ mapWindow d t

-- | Is @t@ directly above @dk@ in the stacking order?  'queryTree'
-- lists the root's children from bottom to top.
stackedRightAbove :: Display -> Window -> Window -> X Bool
stackedRightAbove d dk t = do
    root <- asks theRoot
    (_, _, ws) <- io $ queryTree d root
    return $ case dropWhile (/= dk) ws of
        (_ : next : _) -> next == t
        _              -> False

-- | Is there a fullscreen window on the workspace shown on the screen
-- containing the given point?  A window counts as fullscreen if it has
-- @_NET_WM_STATE_FULLSCREEN@ set (EWMH fullscreen) or is floated over the
-- whole screen (e.g. @doFullFloat@).
fullscreenOnScreenAt :: Position -> Position -> X Bool
fullscreenOnScreenAt px py = do
    msc <- pointScreen px py
    ws  <- gets windowset
    let sc  = fromMaybe (W.current ws) msc
        wins = W.integrate' . W.stack . W.workspace $ sc
        fullFloat w = M.lookup w (W.floating ws) == Just (W.RationalRect 0 0 1 1)
    if any fullFloat wins
        then return True
        else withDisplay $ \d -> do
            wmState <- getAtom "_NET_WM_STATE"
            fsAtom  <- getAtom "_NET_WM_STATE_FULLSCREEN"
            not . null <$> filterM (hasState d wmState fsAtom) wins
  where
    hasState d wmState fsAtom w = do
        prop <- io $ getWindowProperty32 d wmState w
        return $ maybe False (elem (fi fsAtom)) prop

------------------------------------------------------------------------
-- Helpers

-- | Both @WM_CLASS@ strings (instance and class).  Some programs, xmobar
-- among them, set a single string, which Xlib returns as the instance
-- name with an empty class, so match on either.
windowClass :: Window -> X [String]
windowClass w = withDisplay $ \d ->
    fromMaybe [] <$> userCode (io $ (\h -> [resName h, resClass h]) <$> getClassHint d w)

attributes :: Window -> X (Maybe WindowAttributes)
attributes w = withDisplay $ \d -> userCode (io $ getWindowAttributes d w)

-- Constants from @<X11/X.h>@ that the X11 bindings do not export.
xCWSibling, xCWStackMode :: CULong
xCWSibling   = 32   -- CWSibling   (1<<5)
xCWStackMode = 64   -- CWStackMode (1<<6)

xAbove :: CInt
xAbove = 0          -- Above

fi :: (Integral a, Num b) => a -> b
fi = fromIntegral
