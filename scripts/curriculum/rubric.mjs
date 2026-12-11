// The rubric a page is reviewed against, and the version every review, defect
// score and run identity carries.
//
// The list is the reference a critique names the page against. It is versioned
// because a human-sampled calibration does not exist yet: a page reviewed under
// one list is not comparable with a page reviewed under another, so the version
// travels with the review file and with the run's identity.

export const RUBRIC_VERSION = 1;

export const RUBRIC = [
  {
    id: "label-matches-control",
    rule: "Every control carries a visible label that says what it does.",
    example:
      "A button that submits a sign-up reads \"Create account\", not \"Submit\" or \"Continue\".",
  },
  {
    id: "prominent-next-step",
    rule: "The control that advances the task is the most prominent one on the screen.",
    example:
      "The single \"Pay invoice\" button is drawn larger than the \"Remember this card\" checkbox beside it.",
  },
  {
    id: "unusable-explained",
    rule: "A control that cannot be used shows why it cannot be used.",
    example:
      "A disabled \"Publish\" button carries \"Accept the rights statement to enable publishing\".",
  },
  {
    id: "visible-state-change",
    rule: "A state change is visible on the screen as soon as it happens.",
    example:
      "Ticking \"Daily digest\" writes \"Daily digest: on\" beside it and the tick is painted.",
  },
  {
    id: "confirmation-in-place",
    rule: "A confirmation appears where the person is looking and agrees with the visible state.",
    example:
      "Deleting a draft asks \"Delete this draft?\" on the draft, and its Delete button deletes it.",
  },
];

export function rubricItem(id) {
  return RUBRIC.find((item) => item.id === id) ?? null;
}
