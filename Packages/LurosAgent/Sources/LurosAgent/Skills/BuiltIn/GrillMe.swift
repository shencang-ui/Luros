extension BuiltInSkills {
    static let grillMe = SkillDocument(
        name: "grill-me",
        description: "Before starting a plan of the user's, grill it until nothing is ambiguous: one question at a time, each with a recommended answer, and no question whose answer is in the code, the docs or the logs. `/grill-me` may name the plan to grill.",
        body: """
        # grill-me

        Grill this plan until nothing about it is ambiguous, and agree on what is to be built before any of it is.

        - Ask one question at a time, then stop for the answer. Never a string of questions in one message.
        - Offer your recommended answer with every question, so that most replies are a yes. A recommendation is not a decision: the plan stays the user's.
        - Never ask a fact you can find yourself. Read the project, the code, the logs, the documentation and answer it there; stop only for the choices that are genuinely the user's to make.
        - Walk the decision tree one branch at a time, taking the choice that decides the others first.
        - Stop when the questions run out: write the decisions you agreed on as a short list, get them confirmed, and only then start.

        What to grill (when this is empty, first ask what the work is):

        $ARGUMENTS
        """
    )
}
