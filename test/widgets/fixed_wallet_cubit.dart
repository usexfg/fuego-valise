import 'package:flutter_bloc/flutter_bloc.dart';
import 'package:fuego/bloc/wallet/wallet_cubit.dart';

class FixedWalletCubit extends Cubit<WalletState> implements WalletCubit {
  FixedWalletCubit([super.initialState = const WalletState()]);

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
