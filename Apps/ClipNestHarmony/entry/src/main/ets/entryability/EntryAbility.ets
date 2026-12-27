import { AbilityConstant, UIAbility, Want } from '@kit.AbilityKit';
import { window } from '@kit.ArkUI';
import { IncomingSharePayload, parseShareWant } from '../platform/ShareIntentParser';
import { ClipNestViewModel } from '../viewmodel/ClipNestViewModel';

export const APP_STORAGE_VM_KEY = 'clipnest_view_model';

/** HarmonyOS NEXT Stage-Model EntryAbility for ClipNest (剪存). */
export default class EntryAbility extends UIAbility {
  private viewModel?: ClipNestViewModel;
  private pendingShare?: IncomingSharePayload;

  onCreate(want: Want, _launchParam: AbilityConstant.LaunchParam): void {
    this.viewModel = new ClipNestViewModel(this.context);
    AppStorage.setOrCreate<ClipNestViewModel>(APP_STORAGE_VM_KEY, this.viewModel);
    this.pendingShare = parseShareWant(want);
  }

  onNewWant(want: Want, _launchParam: AbilityConstant.LaunchParam): void {
    const share = parseShareWant(want);
    if (share && this.viewModel) void this.viewModel.handleIncomingShare(share);
  }

  onWindowStageCreate(windowStage: window.WindowStage): void {
    windowStage.loadContent('pages/Index', (err) => {
      if (!err?.code && this.viewModel) {
        const vm = this.viewModel;
        void vm.startIfNeeded().then(() => {
          const share = this.pendingShare;
          this.pendingShare = undefined;
          if (share) void vm.handleIncomingShare(share);
        });
      }
    });
  }

  onForeground(): void { void this.viewModel?.onAppForeground(); }
  onDestroy(): void { void this.viewModel?.shutdown(); }
}
