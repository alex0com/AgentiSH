# To do

## Next: keep the agent working when the app leaves the screen

Today an on-device reply stops when the app goes to the background:
`AppModel.scenePhaseChanged(.background)` calls `stopAllGenerations()` for on-device models,
because iOS doesn't let background apps use the GPU (MLX). The background-location keep-alive
(`BackgroundLocation`) keeps the app and Linux running, but not the GPU. Server-model replies
already continue when location access is allowed; without it they stop after about 30 seconds
(`BackgroundActivity`'s background task).

Plan: one `BGContinuedProcessingTask` (iOS 26+) per agent reply.

- First check on the iPhone 17 Pro Max whether `BGTaskScheduler.supportedResources` contains
  `.gpu`: that decides whether on-device replies can continue at all.
- Submit a `BGContinuedProcessingTaskRequest` when the user sends (the app must be in the
  foreground), identifier `$(PRODUCT_BUNDLE_IDENTIFIER).reply.<conversation ID>`; list
  `$(PRODUCT_BUNDLE_IDENTIFIER).reply.*` in `BGTaskSchedulerPermittedIdentifiers`.
- Title: project and task; subtitle: the current step ("Thinking…", "Running `npm test`…");
  progress in agent turns (the system expires tasks that look stalled).
- `requiredResources = .gpu` only for on-device models on devices that support it; needs the
  `com.apple.developer.background-tasks.continued-processing.gpu` entitlement on the App ID.
- Stop on-device replies in the background only when the GPU wasn't granted (unsupported device,
  submission failed, or the task expired); handle expiration and the user cancelling from the
  Live Activity like Stop.
- For server models the task also covers the case where location access is denied.
- Keep Linux running while the task runs (like `BackgroundActivity` today).
